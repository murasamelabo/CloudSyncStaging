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
    // 評価するオブジェクト: user か group。画面を読み直しても（言語の切り替えなど）同じにする
    kind: (() => { try { return sessionStorage.getItem('css-kind') === 'group' ? 'group' : 'user'; } catch { return 'user'; } })(),
  };
  const isGroupKind = () => S.kind === 'group';
  // ユーザーとグループで文言を変える（後の 2 つがグループのときの文言）
  const K = (ja, en, gja, gen) => isGroupKind() ? L(gja, gen) : L(ja, en);

  // ---- API ----
  async function api(method, name, data) {
    // X-Css-Lang: サーバーは、エラーや確認の文、進み具合などをこの言語で返す
    const opt = { method, headers: { 'X-Css-Token': TOKEN, 'X-Css-Lang': CSS_LANG } };
    let url = '/api/' + name;
    // どの要求にも、評価するオブジェクトの種類を付ける（使わない API は無視する）
    data = { ...(data || {}), objectType: S.kind };
    if (method === 'GET') url += '?' + new URLSearchParams(data);
    if (method === 'POST') { opt.headers['Content-Type'] = 'application/json; charset=utf-8'; opt.body = JSON.stringify(data); }
    let res;
    try { res = await fetch(url, opt); } catch (e) { throw new Error(L('Web UI のサーバーにつながりません（終了しましたか）', 'Cannot reach the Web UI server (has it quit?)')); }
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
    if (sec < 60) return L('さっき', 'just now');
    if (sec < 3600) return L(`${Math.floor(sec / 60)} 分前`, `${Math.floor(sec / 60)} min ago`);
    if (sec < 86400) return L(`${Math.floor(sec / 3600)} 時間前`, `${Math.floor(sec / 3600)} hr ago`);
    return L(`${Math.floor(sec / 86400)} 日前`, `${Math.floor(sec / 86400)} ${Math.floor(sec / 86400) === 1 ? 'day' : 'days'} ago`);
  }
  function isoMinutes(p) { const m = /PT(?:(\d+)H)?(?:(\d+)M)?/.exec(p || ''); return m ? (+(m[1] || 0)) * 60 + (+(m[2] || 0)) : null; }

  // ---- 同期の制御（上のパネル） ----
  const JOBCODE = { Active: [L('有効', 'Active'), 'b-ok fill'], Paused: [L('一時停止中', 'Paused'), 'b-warn fill'], Quarantine: [L('隔離', 'Quarantined'), 'b-error fill'], NotRun: [L('未実行', 'Not run yet'), 'b-plain'], NotConfigured: [L('未構成', 'Not configured'), 'b-plain'] };
  const LAST = { Succeeded: [L('成功', 'Succeeded'), 'b-ok'], Failed: [L('失敗', 'Failed'), 'b-error fill'], Warning: [L('警告', 'Warning'), 'b-warn'], Reset: [L('restart の直後', 'Just restarted'), 'b-plain'], InProgress: [L('実行中', 'In progress'), 'b-info'] };
  const STAGE = { Staging: [L('ステージング中', 'Staging'), 'b-warn fill'], Published: [L('反映済み', 'Published'), 'b-ok fill'], Undone: [L('取り消し済み', 'Undone'), 'b-plain'] };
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
    $('#cfg').textContent = st.configuration ? L(`構成: ${st.configuration}`, `Configuration: ${st.configuration}`) : '';
    $('#src').textContent = `AD: ${st.adSource}`;
    const j = st.job;
    if (!j) {
      $('#job-state').innerHTML = `<span class="err">${esc(st.jobError || L('状態を読めません', 'Cannot read the status'))}</span>`;
    } else {
      const iv = isoMinutes(j.interval);
      $('#job-state').innerHTML = badge(JOBCODE[j.code], j.code) + (iv ? `<span class="muted small">${L(`間隔 ${iv} 分`, `Every ${iv} min`)}</span>` : '');
      const last = j.lastEnded ? `${badge(LAST[j.lastState], j.lastState)}<span class="t">${esc(V.fmtTime(j.lastEnded, false))}</span><span class="muted small">${esc(ago(j.lastEnded))}</span>`
        : (j.lastState ? badge(LAST[j.lastState], j.lastState) : '<span class="faint">—</span>');
      $('#last-run').innerHTML = last + (j.lastError ? ` <span class="err" title="${esc(j.lastError)}">${L('エラーあり', 'Errors')}</span>` : '');
      $('#last-run').title = j.lastError || '';
      $('#quarantine').innerHTML = j.quarantine ? `<span class="badge b-error fill">${esc(j.quarantine)}</span>` : `<span class="muted">${L('なし', 'None')}</span>`;
    }
    const sg = st.staging;
    if (!sg || !sg.sameJob) $('#staging').innerHTML = `<span class="muted">${L('していない', 'Not staging')}</span>`;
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
    $('#ed-banner').textContent = L('式を試すことはできますが、保存するには「ステージング開始」を押してください。同期ジョブの今のルールを作業フォルダーに退避し、同期ジョブを一時停止します（止めているあいだ、AD の変更は Entra に流れません）。',
      'You can try expressions, but to save them, select "Start staging". This backs up the sync job\'s current rules to the workspace folder and pauses the sync job (while it is paused, AD changes do not flow to Entra).');
  }

  // 停止からの経過（1 秒ごと）
  function tick() {
    const st = S.status;
    const el = $('#paused-for');
    if (!st || !st.job || !el) return;
    const j = st.job;
    if (j.code === 'Paused' && j.pausedForSec != null) {
      const sec = j.pausedForSec + (Date.now() - S.statusAt) / 1000;
      el.innerHTML = `<span class="t">${dur(sec)}</span>`;
      el.classList.toggle('long', sec >= 3600);
      el.title = L(`ツールで ${V.fmtTime(j.pausedByToolAt)} に一時停止`, `Paused by this tool at ${V.fmtTime(j.pausedByToolAt)}`);
    } else if (j.code === 'Paused') {
      el.innerHTML = `<span class="muted small">${L('ツールの外で停止', 'Paused outside this tool')}</span>`;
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
    catch (e) { toast(L('この操作はできません', 'This operation is not available'), 'error', [e.message]); return; }
    finally { btn.classList.remove('busy'); }
    const changes = plan.changes ? [].concat(plan.changes) : [];
    const danger = action === 'publish' || action === 'undo';
    let resume = '';
    if (plan.resume) {
      const none = action === 'publish' || action === 'undo';
      const noneHint = action === 'publish' ? L('ルールだけを書き換えて、同期ジョブは止めたままにします', 'Updates only the rules and keeps the sync job paused') : L('ルールだけを元に戻して、同期ジョブは止めたままにします', 'Restores only the rules and keeps the sync job paused');
      resume = `<div class="dlg-sec"><h3>${L('再開の方法', 'How to resume')}</h3><div class="radios">
        <label><input type="radio" name="resume" value="start" checked><span>${L('再開する（start）', 'Resume (start)')}<div class="hint">${L(`止めたところから同期を続けます。1 分ほどで次の実行が始まり、止めていたあいだの AD の変更が Entra に流れます。
          ルールを書き換えたときは、その実行で、スコープ内の全員を新しいルールで処理します`, `Continues syncing from where it stopped. The next run starts in about a minute, and AD changes made while the job was paused flow to Entra.
          If you changed the rules, that run processes everyone in scope with the new rules`)}</div></span></label>
        <label><input type="radio" name="resume" value="restart"><span>${L('やり直して再開する（restart）', 'Restart from scratch (restart)')}<div class="hint">${L(`どこまで同期したかの記録を消して、すぐに実行を始めます。その実行では、AD で変わっていないユーザーも含めて、スコープ内の全員を評価し直します。
          前の実行で失敗して再試行を待っているユーザーの記録も消し、隔離されていれば一時的に解除します。人数が多いと時間がかかります。
          ポータルの「プロビジョニングの再起動」と同じ操作です。属性の式を反映するだけなら「再開する」で足ります。スコープを変えたときは、こちらを勧めます`, `Clears the record of how far the sync has progressed and starts a run right away. That run re-evaluates everyone in scope, including users that have not changed in AD.
          It also clears the records of users waiting for a retry after a failed run, and temporarily releases the job from quarantine if it is quarantined. With many users, this takes time.
          This is the same as the portal's “Restart provisioning”. To publish attribute expressions, “Resume” is enough. When you change the scope, this option is recommended`)}</div></span></label>
        ${none ? `<label><input type="radio" name="resume" value="none"><span>${L('再開しない（一時停止のまま）', 'Don\'t resume (stay paused)')}<div class="hint">${L(`${noneHint}。再開するまで、Entra の値は変わりません`, `${noneHint}. Values in Entra do not change until you resume`)}</div></span></label>` : ''}
      </div></div>`;
    }
    // Graph に書き込むかどうか（再開の方法で変わる）
    const writeMsg = () => {
      const r = $('input[name="resume"]:checked', dlg);
      const writes = plan.graphWrite || (r && r.value !== 'none');
      return writes ? L('Graph に書き込みます', 'Writes to Microsoft Graph') : L('Graph には書き込みません', 'Does not write to Microsoft Graph');
    };
    openDialog(`<div class="dlg-head"><h2>${esc(plan.title)}</h2><div class="target">${L('対象', 'Target')}: ${esc(plan.target)}</div></div>
      <div class="dlg-body">
        <ul class="lines">${plan.lines.map((l) => `<li>${esc(l)}</li>`).join('')}</ul>
        ${(plan.warnings || []).map((w) => `<div class="dlg-warn">${esc(w)}</div>`).join('')}
        ${changes.length ? `<div class="dlg-sec"><h3>${action === 'undo' ? L(`元に戻す変更（${changes.length} 件）`, `Changes to revert (${changes.length})`) : L(`反映する変更（${changes.length} 件）`, `Changes to publish (${changes.length})`)}</h3><div class="change-list">${changes.map(V.changeHtml).join('')}</div></div>` : ''}
        ${resume}
      </div>
      <div class="dlg-foot"><span class="msg" id="dlg-msg"></span>
        <button class="btn" id="dlg-cancel">${L('キャンセル', 'Cancel')}</button>
        <button class="btn ${danger ? 'danger' : 'primary'}" id="dlg-ok">${esc(plan.confirm)}</button></div>`);
    $('#dlg-msg').textContent = writeMsg();
    $$('input[name="resume"]', dlg).forEach((el) => el.addEventListener('change', () => { $('#dlg-msg').textContent = writeMsg(); }));
    $('#dlg-cancel').onclick = closeDialog;
    $('#dlg-ok').onclick = async () => {
      const r = $('input[name="resume"]:checked', dlg);
      $('#dlg-ok').disabled = true; $('#dlg-cancel').disabled = true;
      $('#dlg-ok').classList.add('busy');
      $('#dlg-msg').textContent = L('実行しています…', 'Running…');
      try {
        const res = await api('POST', 'control', { action, resume: r ? r.value : 'start' });
        closeDialog();
        const warn = (res.log || []).some((l) => l.Level === 'warn');
        // 英語は操作ごとの文（サーバーの confirm は「開始する」などの動詞）
        const doneEn = { start: 'Staging started', publish: 'Rules published', undo: 'Staging undone', pause: 'Sync job paused', resume: 'Sync job resumed' }[action] || `Done: ${plan.confirm}`;
        toast(L(`${plan.confirm.replace(/する$/, '')}しました`, doneEn), warn ? 'warn' : 'ok', res.log);
        S.status = res.status; S.statusAt = Date.now(); renderStatus();
        await loadMappings();
      } catch (e) {
        closeDialog();
        toast(L('失敗しました', 'Failed'), 'error', [e.message]);
        loadStatus();
      }
    };
  }

  // ---- 終了 ----
  function openExit() {
    const j = S.status && S.status.job;
    const paused = j && j.code === 'Paused';
    const pausedFor = j && j.pausedForSec != null ? dur(j.pausedForSec + (Date.now() - S.statusAt) / 1000) : null;
    openDialog(`<div class="dlg-head"><h2>${L('Web UI を終了します', 'Quit the Web UI')}</h2></div>
      <div class="dlg-body"><ul class="lines"><li>${L('Web UI のサーバーを止めます。同期ジョブの状態は変えません。', 'Stops the Web UI server. The state of the sync job does not change.')}</li></ul>
      ${paused ? `<div class="dlg-warn">${L(`同期ジョブは一時停止したままです${pausedFor != null ? `（停止から ${pausedFor}）` : ''}。止めたままにしないよう、確認が済んだら反映か取り消しをしてください。`,
        `The sync job is still paused${pausedFor != null ? ` (paused for ${pausedFor})` : ''}. Don't leave it paused: when you finish checking, publish or undo the changes.`)}</div>` : ''}</div>
      <div class="dlg-foot"><button class="btn" id="dlg-cancel">${L('キャンセル', 'Cancel')}</button><button class="btn primary" id="dlg-ok">${L('終了する', 'Quit')}</button></div>`);
    $('#dlg-cancel').onclick = closeDialog;
    $('#dlg-ok').onclick = async () => {
      try { await api('POST', 'shutdown'); } catch { /* 止まったあとは応答がないことがある */ }
      S.ended = true;
      closeDialog();
      document.body.innerHTML = `<div class="ended"><h1>${L('終了しました', 'The Web UI has quit')}</h1><p>${L('Web UI のサーバーを止めました。このタブは閉じてかまいません。', 'The Web UI server has stopped. You can close this tab.')}</p></div>`;
    };
  }

  // ---- ユーザーの選択 ----
  async function loadUsers(refresh) {
    const r = await api('GET', 'users', refresh ? { refresh: '1' } : undefined);
    S.users = r.users || [];
    S.usersMore = r.more || 0;
    return S.users;
  }
  const scopeMini = (u) => u.before || u.after
    ? `<span class="badge ${u.before && u.after ? 'b-ok' : u.after ? 'c-create' : 'c-delete'}">${u.before && u.after ? L('スコープ内', 'In scope') : u.after ? L('変更後に入る', 'Enters scope') : L('変更後に外れる', 'Leaves scope')}</span>`
    : `<span class="badge b-plain">${L('スコープ外', 'Out of scope')}</span>`;

  const pickerPlaceholder = () => K('ユーザーを検索（名前、UPN）', 'Search users (name, UPN)', 'グループを検索（名前、DN）', 'Search groups (name, DN)');
  function picker(host, onPick) {
    host.innerHTML = `<div class="picker"><input type="text" placeholder="${esc(pickerPlaceholder())}" autocomplete="off" spellcheck="false"><div class="pk-list" hidden></div></div>`;
    const input = $('input', host), list = $('.pk-list', host);
    // 候補はサーバーで探す（人数が多くても、画面には全員を持たない）。何も入れていないときは、最初に読んだ候補を出す
    let items = [], hl = -1, current = null, more = 0, seq = 0, timer = null;
    const label = (u) => `${u.sam}${u.displayName ? L(`（${u.displayName}）`, ` (${u.displayName})`) : ''}`;
    function draw() {
      hl = -1;
      list.innerHTML = (items.length ? items.map((u, i) => `<div class="pk-item" data-i="${i}"><span class="pk-name">${esc(u.sam || '')}</span><span class="pk-sub">${esc(u.displayName || '')} ${esc(u.upn || '')}</span>${scopeMini(u)}</div>`).join('')
        : `<div class="pk-empty">${K('見つかりません', 'No users found', '見つかりません', 'No groups found')}</div>`) +
        (more ? `<div class="pk-empty">${K(`ほかに ${more} 人います。名前を足して絞り込んでください`, `${more} more ${more === 1 ? 'user' : 'users'}. Type more of the name to narrow the list`,
          `ほかに ${more} 個あります。名前を足して絞り込んでください`, `${more} more ${more === 1 ? 'group' : 'groups'}. Type more of the name to narrow the list`)}</div>` : '');
      list.hidden = false;
    }
    function show() {
      const q = current && input.value === label(current) ? '' : input.value.trim();
      clearTimeout(timer);
      const my = ++seq;
      if (!q) { items = S.users || []; more = S.usersMore || 0; draw(); return; }
      items = []; more = 0; hl = -1;
      list.innerHTML = `<div class="pk-empty">${L('探しています…', 'Searching…')}</div>`;
      list.hidden = false;
      timer = setTimeout(async () => {
        try {
          const r = await api('GET', 'users', { q });
          if (my !== seq) return;
          items = r.users || []; more = r.more || 0;
        } catch (e) {
          if (my !== seq) return;
          items = []; more = 0;
          toast(K('ユーザーを探せません', 'Cannot search users', 'グループを探せません', 'Cannot search groups'), 'error', [e.message]);
        }
        if (document.activeElement === input) draw();
      }, 250);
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
    return {
      set(u) { current = u; input.value = u ? label(u) : ''; },
      get: () => current,
      // 評価するオブジェクトの種類を変えたとき
      reset() { current = null; input.value = ''; items = []; more = 0; list.hidden = true; input.placeholder = pickerPlaceholder(); },
    };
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
    $('#map-count').textContent = L(`${list.length} 件${nChanged ? `（変更 ${nChanged} 件）` : ''}`, `${list.length} ${list.length === 1 ? 'mapping' : 'mappings'}${nChanged ? ` (${nChanged} changed)` : ''}`);
    $('#map-items').innerHTML = list.map((r) => `<div class="mi${r.target === S.sel ? ' sel' : ''}" data-target="${esc(r.target)}">
        <div class="mi-top"><span class="mi-name">${esc(r.target)}</span>${r.changed ? `<span class="badge c-update">${L('変更', 'Changed')}</span>` : ''}${r.merged ? `<span class="badge b-warn">${L('式が 2 つ', '2 expressions')}</span>` : ''}</div>
        <div class="mi-expr">${r.expression == null ? L('（削除）', '(removed)') : esc(r.expression)}</div></div>`).join('') || `<div class="empty">${L('一致するマッピングはありません', 'No matching mappings')}</div>`;
  }

  function renderChanges() {
    const ch = [].concat((S.mappings && S.mappings.changes) || []);
    const warn = [].concat((S.mappings && S.mappings.warnings) || []);
    const editable = !!(S.mappings && S.mappings.editable);
    const portal = S.mappings && S.mappings.portal;
    const tools = editable ? `<div class="spacer"></div>
        <button class="btn small" id="ed-import" data-icon="upload" title="${esc(L('スキーマの JSON を、変更後のスキーマとして読み込みます', 'Imports a schema JSON file as the proposed schema'))}">${L('JSON を読み込む', 'Import JSON')}</button>
        <button class="btn small" id="ed-export" data-icon="download" title="${esc(L('変更後のスキーマ（schema-proposed.json）を JSON で保存します', 'Saves the proposed schema (schema-proposed.json) as a JSON file'))}">${L('JSON を書き出す', 'Export JSON')}</button>
        <button class="btn small" id="ed-connect" data-icon="upload" title="${esc(L('Entra Connect Sync の Synchronization Rules Editor で書き出した規則（.ps1）から、移行ルールを作って読み込みます', 'Creates migration rules from rules exported with the Entra Connect Sync Synchronization Rules Editor (.ps1) and imports them'))}">${L('Connect の規則を読み込む', 'Import Connect rules')}</button>
        <input type="file" id="ed-import-file" accept=".json,application/json" hidden>
        <input type="file" id="ed-connect-file" accept=".ps1" multiple hidden>` : '';
    $('#ed-changes').innerHTML = `<div class="card-head"><h2>${L('変更後のルールの変更点', 'Changes in the proposed rules')}</h2><span class="badge b-plain">${L(`${ch.length} 件`, `${ch.length}`)}</span><span class="muted small">${editable ? L('ステージング開始時のスキーマと、変更後のスキーマ（schema-proposed.json）の違い', 'Differences between the schema when staging started and the proposed schema (schema-proposed.json)') : L('ステージング中ではありません', 'Not staging')}</span>${tools}</div>
      <div class="card-body">${portal ? portalHtml(portal) : ''}${warn.map((w) => `<div class="dlg-warn">${esc(w)}</div>`).join('')}${ch.length ? `<div class="change-list">${ch.map(V.changeHtml).join('')}</div>` : `<div class="muted small">${L('変更はありません', 'No changes')}</div>`}</div>`;
    V.fillIcons($('#ed-changes'));
    if (editable) {
      $('#ed-import').onclick = () => $('#ed-import-file').click();
      $('#ed-import-file').onchange = (e) => { const f = e.target.files[0]; e.target.value = ''; if (f) importSchemaFile(f); };
      $('#ed-export').onclick = exportSchema;
      $('#ed-connect').onclick = () => $('#ed-connect-file').click();
      $('#ed-connect-file').onchange = (e) => { const fs = Array.from(e.target.files || []); e.target.value = ''; if (fs.length) importConnectFiles(fs); };
    }
    const pb = $('#ed-portal-import');
    if (pb) pb.onclick = () => openImport({ source: 'job' });
  }

  // ステージング中にジョブのスキーマが変わったとき（ポータルでの編集など）
  function portalHtml(p) {
    const ch = [].concat(p.changes || []);
    const how = p.proposedEdited
      ? L('式エディターでの変更（schema-proposed.json）とジョブのスキーマの両方が、ステージング開始時から変わっているため、このままでは反映できません。ジョブのスキーマを取り込むと、式エディターでの変更は作業フォルダーの backups に退避して、ジョブのスキーマに置き換えます。',
        'Both the changes made in the Expression editor (schema-proposed.json) and the job\'s schema have changed since staging started, so you cannot publish as is. If you import the job\'s schema, the changes made in the Expression editor are backed up to backups in the workspace folder and replaced with the job\'s schema.')
      : L('式エディターでは編集していないので、全体実行と反映では、ジョブのスキーマを変更後のルールとして使います。式エディターで続けて編集するときは、先に取り込んでください。',
        'You have not edited anything in the Expression editor, so the full run and publish use the job\'s schema as the proposed rules. To keep editing in the Expression editor, import it first.');
    return `<div class="flash warn portal">
        <div><b>${L('ジョブのスキーマが、ステージング開始の後に変わっています（ポータルでの編集など）', 'The job\'s schema has changed since staging started (for example, it was edited in the portal)')}</b></div>
        <div class="small">${esc(how)}</div>
        ${[].concat(p.warnings || []).map((w) => `<div class="dlg-warn">${esc(w)}</div>`).join('')}
        ${ch.length ? `<details><summary>${L(`ジョブのスキーマの変更（${ch.length} 件）`, `Changes in the job's schema (${ch.length})`)}</summary><div class="change-list">${ch.map(V.changeHtml).join('')}</div></details>` : ''}
        <div><button class="btn small" id="ed-portal-import" data-icon="download">${L('ジョブのスキーマを取り込む', 'Import the job\'s schema')}</button></div>
      </div>`;
  }

  async function importSchemaFile(file) {
    let text;
    try { text = await file.text(); } catch (e) { toast(L('ファイルを読めません', 'Cannot read the file'), 'error', [e.message]); return; }
    openImport({ source: 'file', json: text, fileName: file.name });
  }

  // 読み込む前に、変更点を確認ダイアログに出す（Graph には書き込まない）
  async function openImport(req) {
    let plan;
    try { plan = await api('POST', 'schema-import', { ...req, apply: false }); }
    catch (e) { toast(L('読み込めません', 'Cannot import'), 'error', [e.message]); return; }
    const ch = [].concat(plan.changes || []);
    const fromJob = req.source === 'job';
    const from = fromJob ? L('ジョブの現行スキーマ', 'the job\'s current schema') : L(`ファイル ${req.fileName}`, `the file ${req.fileName}`);
    const lines = [
      L(`${from}を、変更後のスキーマ（作業フォルダーの schema-proposed.json）として読み込みます。Graph には書き込みません。`,
        `Imports ${from} as the proposed schema (schema-proposed.json in the workspace folder). Does not write to Microsoft Graph.`),
      L('今の schema-proposed.json は、作業フォルダーの backups に退避します。', 'Backs up the current schema-proposed.json to backups in the workspace folder.'),
      L('読み込んだ後も、式エディターで続けて編集できます。ジョブに書き込むのは「反映」を押したときです。', 'After the import, you can keep editing in the Expression editor. The tool writes to the job only when you publish.'),
    ];
    if (plan.same) lines.push(L('読み込むスキーマは、ステージング開始時のスキーマと同じです。', 'The schema to import is the same as the schema when staging started.'));
    if (plan.sameAsProposed) lines.push(L('読み込むスキーマは、今の変更後のスキーマと同じです。', 'The schema to import is the same as the current proposed schema.'));
    openDialog(`<div class="dlg-head"><h2>${L('変更後のスキーマを読み込みます', 'Import the proposed schema')}</h2><div class="target">${L(`読み込む元: ${esc(from)}`, `Source: ${esc(fromJob ? 'Job\'s current schema' : req.fileName)}`)}</div></div>
      <div class="dlg-body">
        <ul class="lines">${lines.map((l) => `<li>${esc(l)}</li>`).join('')}</ul>
        ${[].concat(plan.warnings || []).map((w) => `<div class="dlg-warn">${esc(w)}</div>`).join('')}
        ${ch.length ? `<div class="dlg-sec"><h3>${L(`ステージング開始時からの変更（${ch.length} 件）`, `Changes since staging started (${ch.length})`)}</h3><div class="change-list">${ch.map(V.changeHtml).join('')}</div></div>` : ''}
      </div>
      <div class="dlg-foot"><span class="msg" id="dlg-msg">${L('作業フォルダーのファイルだけを変えます', 'Changes only files in the workspace folder')}</span>
        <button class="btn" id="dlg-cancel">${L('キャンセル', 'Cancel')}</button>
        <button class="btn primary" id="dlg-ok">${L('読み込む', 'Import')}</button></div>`);
    $('#dlg-cancel').onclick = closeDialog;
    $('#dlg-ok').onclick = async () => {
      $('#dlg-ok').disabled = true; $('#dlg-cancel').disabled = true;
      try {
        const r = await api('POST', 'schema-import', { ...req, apply: true });
        closeDialog();
        toast(L('変更後のスキーマを読み込みました', 'Imported the proposed schema'), (r.warnings || []).length ? 'warn' : 'ok', [].concat(r.warnings || []).concat(r.backup ? [L(`前の schema-proposed.json: ${r.backup}`, `Previous schema-proposed.json: ${r.backup}`)] : []));
        await loadMappings();
        evaluate();
      } catch (e) {
        closeDialog();
        toast(L('読み込めませんでした', 'Import failed'), 'error', [e.message]);
      }
    };
  }

  // Connect Sync の規則の書き出し（.ps1）を読み、移行ルールにして読み込む。スクリプトはサーバーが構文として読むだけで、実行しない
  async function importConnectFiles(list) {
    const files = [];
    for (const f of list) {
      try { files.push({ name: f.name, text: await f.text() }); } catch (e) { toast(L('ファイルを読めません', 'Cannot read the file'), 'error', [`${f.name}: ${e.message}`]); return; }
    }
    let plan;
    try { plan = await api('POST', 'connect-import', { files, apply: false }); }
    catch (e) { toast(L('Connect の規則を読み込めません', 'Cannot import the Connect rules'), 'error', [e.message]); return; }
    const items = [].concat(plan.items || []);
    const ng = items.filter((i) => i.status === 'NotConverted');
    const approx = items.filter((i) => i.status === 'Approximate');
    const imp = plan.import;
    const ch = imp ? [].concat(imp.changes || []) : [];
    const c = plan.counts || {};
    const where = (i) => { const t = `${esc(i.file)}:${i.line}${i.destination ? ` ${esc(i.destination)}${i.target ? ` → ${esc(i.target)}` : ''}` : ''}`; return `${esc(i.rule)} <span class="cx-where">${L(`（${t}）`, `(${t})`)}</span>`; };
    const itemHtml = (i) => `<div class="dlg-warn"><div><div class="cx-rule">${where(i)}</div><div class="cx-notes">${[].concat(i.notes || []).map(esc).join('<br>')}</div></div></div>`;
    const lines = [
      L('Synchronization Rules Editor で書き出したスクリプトを、実行せずに読みます。今の変更後のスキーマ（schema-proposed.json）に、変換した式とスコープを入れて読み込みます。Graph には書き込みません。',
        'Reads the scripts exported with the Synchronization Rules Editor without running them. Puts the converted expressions and scopes into the current proposed schema (schema-proposed.json) and imports it. Does not write to Microsoft Graph.'),
      L(`規則 ${plan.rules} 個（変換しない規則 ${plan.skippedRules} 個、変換できない規則 ${plan.ngRules || 0} 個）。属性の流れとスコープ: 変換 ${c.Converted || 0}、動きが違うことがある ${c.Approximate || 0}、変換できない ${c.NotConverted || 0}、変換しない ${c.Skipped || 0}。`,
        `${plan.rules} rules (${plan.skippedRules} skipped, ${plan.ngRules || 0} not convertible). Attribute flows and scope: ${c.Converted || 0} converted, ${c.Approximate || 0} whose behavior can differ, ${c.NotConverted || 0} not convertible, ${c.Skipped || 0} skipped.`),
      L('今の schema-proposed.json は、作業フォルダーの backups に退避します。読み込んだ後は、単体テストと全体実行で、変換したルールの結果を確かめてください。',
        'Backs up the current schema-proposed.json to backups in the workspace folder. After the import, check the results of the converted rules with Single-user test and Full run.'),
    ];
    openDialog(`<div class="dlg-head"><h2>${L('Connect Sync の規則から移行ルールを作ります', 'Create migration rules from Connect Sync rules')}</h2><div class="target">${esc([].concat(plan.files || []).join(', '))}</div></div>
      <div class="dlg-body">
        <ul class="lines">${lines.map((l) => `<li>${esc(l)}</li>`).join('')}</ul>
        ${[].concat(plan.notes || []).concat(imp ? [].concat(imp.warnings || []) : []).map((w) => `<div class="dlg-warn">${esc(w)}</div>`).join('')}
        ${imp ? '' : `<div class="dlg-warn">${esc(L('変換できたものがないので、スキーマは変わりません', 'Nothing could be converted, so the schema does not change'))}</div>`}
        ${ng.length ? `<div class="dlg-sec"><h3>${L(`変換できないもの（${ng.length} 件）`, `Not convertible (${ng.length})`)}</h3>${ng.map(itemHtml).join('')}</div>` : ''}
        ${approx.length ? `<div class="dlg-sec"><details><summary><b>${L(`動きが違うことがあるもの（${approx.length} 件）`, `Behavior can differ (${approx.length})`)}</b></summary>${approx.map(itemHtml).join('')}</details></div>` : ''}
        ${ch.length ? `<div class="dlg-sec"><h3>${L(`ステージング開始時からの変更（${ch.length} 件）`, `Changes since staging started (${ch.length})`)}</h3><div class="change-list">${ch.map(V.changeHtml).join('')}</div></div>` : ''}
      </div>
      <div class="dlg-foot"><span class="msg" id="dlg-msg">${L('作業フォルダーのファイルだけを変えます', 'Changes only files in the workspace folder')}</span>
        <button class="btn" id="dlg-cancel">${L('キャンセル', 'Cancel')}</button>
        <button class="btn primary" id="dlg-ok"${imp ? '' : ' disabled'}>${L('読み込む', 'Import')}</button></div>`);
    $('#dlg-cancel').onclick = closeDialog;
    $('#dlg-ok').onclick = async () => {
      $('#dlg-ok').disabled = true; $('#dlg-cancel').disabled = true;
      try {
        const r = await api('POST', 'connect-import', { files, apply: true });
        closeDialog();
        const w = [].concat((r.import && r.import.warnings) || []);
        toast(L('Connect の規則から作った移行ルールを読み込みました', 'Imported the migration rules created from the Connect rules'), (w.length || ng.length) ? 'warn' : 'ok',
          w.concat(ng.length ? [L(`変換できないもの ${ng.length} 件は、手で直してください`, `Fix the ${ng.length} items that could not be converted by hand`)] : []).concat(r.import && r.import.backup ? [L(`前の schema-proposed.json: ${r.import.backup}`, `Previous schema-proposed.json: ${r.import.backup}`)] : []));
        await loadMappings();
        evaluate();
      } catch (e) {
        closeDialog();
        toast(L('読み込めませんでした', 'Import failed'), 'error', [e.message]);
      }
    };
  }

  async function exportSchema() {
    try {
      const r = await api('GET', 'schema-export', { which: 'proposed' });
      const url = URL.createObjectURL(new Blob([r.json], { type: 'application/json' }));
      const a = document.createElement('a');
      a.href = url; a.download = r.fileName;
      document.body.appendChild(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 10000);
    } catch (e) { toast(L('書き出せません', 'Cannot export'), 'error', [e.message]); }
  }

  function fillEditorHead(row) {
    $('#ed-target').textContent = row.target;
    $('#ed-badges').innerHTML = (row.changed ? `<span class="badge c-update">${L('変更あり', 'Changed')}</span>` : '') + (row.merged ? ` <span class="badge b-warn">${L('users と inetOrgPersons で式が違う', 'Expressions differ between users and inetOrgPersons')}</span>` : '');
    $('#ed-flow').textContent = L(`適用: ${row.flowType === 'ObjectAddOnly' ? '作成時だけ（ObjectAddOnly）' : '常に（Always）'}${row.defaultValue ? `、既定値 ${row.defaultValue}` : ''}`,
      `Apply: ${row.flowType === 'ObjectAddOnly' ? 'only during object creation (ObjectAddOnly)' : 'always'}${row.defaultValue ? `, default value ${row.defaultValue}` : ''}`);
    $('#ed-before').innerHTML = row.beforeExpression == null ? `<span class="faint">${L('（なし）', '(none)')}</span>` : esc(row.beforeExpression);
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
    $('#ed-dirty').textContent = dirty ? L('● 保存していない変更があります', '● Unsaved changes') : '';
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
    if (!S.sample) { box.innerHTML = `<div class="evaluating">${isGroupKind() ? L('サンプルのグループを選ぶと、ここに式の結果が出ます', 'Select a sample group to see the result of the expression here') : L('サンプルのユーザーを選ぶと、ここに式の結果が出ます', 'Select a sample user to see the result of the expression here')}</div>`; return; }
    if (!expr.trim()) { box.innerHTML = `<div class="evaluating">${L('式を入力してください', 'Enter an expression')}</div>`; return; }
    const seq = ++S.evalSeq;
    const prev = $('.res-grid', box);
    if (prev) prev.style.opacity = '.45';
    else box.innerHTML = `<div class="evaluating"><span class="spinner"></span>${L('評価しています…', 'Evaluating…')}</div>`;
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
    // Entra に一致するものがないときは、属性を比べない（EntraMapped も false）ので、先に確かめる
    const entra = !r.user.entraId ? `<span class="note">${K('Entra に一致するユーザーなし', 'No matching user in Entra', 'Entra に一致するグループなし（グループを読む権限がないときは、比べません）', 'No matching group in Entra (not compared without permission to read groups)')}</span>`
      : a.EntraMapped === false ? `<span class="note">${L('この属性は Entra の値と比べません', 'This attribute is not compared with the value in Entra')}</span>`
        : V.valsHtml(a.Entra, a.EntraWillChange ? a.After : undefined, 'del');
    const noValue = `<span class="faint">${L('（値なし）', '(no value)')}</span>`;
    $('#ed-result').innerHTML = `<div class="res-grid">
        <div class="res-box"><div class="rb-lbl">${L('変更前の式の結果', 'Result of the before expression')}</div>${a.Before === undefined ? '' : V.valsHtml(a.Before, changed ? a.After : undefined, 'del')}${err(a.BeforeError)}</div>
        <div class="res-box main"><div class="rb-lbl">${L('編集中の式の結果', 'Result of the expression you are editing')}</div>${V.valsHtml(a.After, changed ? a.Before : undefined, 'add')}${err(a.AfterError)}</div>
        <div class="res-box"><div class="rb-lbl">${L('Entra の現在値', 'Current value in Entra')}</div>${entra}</div>
      </div>
      <div class="res-meta">
        <span>${L('ルールの変更で', 'Rule change:')} ${V.statusBadge(a.Status)}</span>
        <span>${L('Entra の値は', 'Value in Entra:')} ${V.entraBadge(a.EntraWillChange)}</span>
        ${a.Note ? `<span class="note">${esc(a.Note)}</span>` : ''}
        <span class="faint small">${L(`評価: API で ${r.stats.api} 回、保存した結果を使って ${r.stats.cache} 回、API を使わずに ${r.stats.local} 回（${(r.stats.ms / 1000).toFixed(1)} 秒）`,
          `Evaluated: ${r.stats.api} by API, ${r.stats.cache} from saved results, ${r.stats.local} without the API (${(r.stats.ms / 1000).toFixed(1)} s)`)}</span>
      </div>
      ${(r.inputs || []).length ? `<div class="res-inputs">${L('入力', 'Inputs')}: ${r.inputs.map((i) => `<code>${esc(i.name)}</code> = ${i.values.length ? esc(i.values.join('; ')) : noValue}`).join(L('、 ', ', '))}</div>` : ''}
      ${(r.missing || []).length ? `<div class="dlg-warn">${L(`AD のスナップショットに ${esc(r.missing.join(', '))} がありません。値がないものとして評価しました。`, `The AD snapshot does not have ${esc(r.missing.join(', '))}. Evaluated as having no value.`)}</div>` : ''}`;
    $('#ed-scope').innerHTML = `${L('変更前', 'Before')} ${V.scopeHtml(r.scope.before, r.scope.beforeReason)} <span class="arrow">→</span> ${L('変更後', 'After')} ${V.scopeHtml(r.scope.after, r.scope.afterReason)}`;
  }

  async function saveMapping() {
    const btn = $('#ed-save');
    btn.classList.add('busy'); btn.disabled = true;
    try {
      const r = await api('POST', 'mapping-save', { target: S.sel, expression: $('#ed-expr').value });
      toast(L(`${r.target} を変更後のルールに保存しました`, `Saved ${r.target} to the proposed rules`), 'ok', [
        L(`「${r.before}」→「${r.after}」`, `"${r.before}" → "${r.after}"`),
        r.objectType === 'Group' ? L(`AD の group のマッピング（${r.objectMappings} 件）に式を入れました`, `Put the expression in the AD group mapping (${r.objectMappings})`)
          : L(`AD の user と inetOrgPerson の両方のマッピング（${r.objectMappings} 件）に同じ式を入れました`, `Put the same expression in both the AD user and inetOrgPerson mappings (${r.objectMappings})`),
        L('同期ジョブにはまだ書き込んでいません。書き込むのは「反映して再開」を押したときです', 'Nothing is written to the sync job yet. The tool writes to it when you select "Publish and resume"'),
      ]);
      S.saved = $('#ed-expr').value.trim();
      $('#ed-expr').value = S.saved;
      await loadMappings();
    } catch (e) { toast(L('保存できませんでした', 'Save failed'), 'error', [e.message]); }
    finally { btn.classList.remove('busy'); updateDirty(); }
  }

  async function revertMapping() {
    try {
      const r = await api('POST', 'mapping-revert', { target: S.sel });
      toast(L(`${r.target} を変更前の式に戻しました`, `Reverted ${r.target} to the before expression`), 'ok', [L(`「${r.after}」`, `"${r.after}"`)]);
      const t = S.sel;
      S.sel = null;
      await loadMappings();
      selectMapping(t);
    } catch (e) { toast(L('戻せませんでした', 'Revert failed'), 'error', [e.message]); }
  }

  // ---- 単体テスト、全体実行（サーバーの専用のランスペースで動く） ----
  async function startJob(kind) {
    const data = { kind, allMappings: kind === 'user' ? $('#unit-all').checked : kind === 'diff' && $('#run-all').checked };
    if (kind === 'diff') {
      data.includeUnchanged = $('#run-unchanged').checked; data.migration = $('#run-migration').checked;
      data.evaluationMode = $('#run-mode').value;
      const n = $('#run-sample').value.trim();
      if (n) {
        if (!/^\d+$/.test(n) || Number(n) > 1000) { toast(L('式ごとのサンプル数は 0〜1000 の数で入れてください', 'Enter a number from 0 to 1000 for the samples per expression'), 'warn'); return; }
        data.sampleSize = Number(n);
      }
      data.searchBase = $('#run-ou').value.split(/[;；\n]/).map((s) => s.trim()).filter(Boolean);
    }
    if (kind === 'user') {
      if (!S.unitUser) { toast(K('ユーザーを選んでください', 'Select a user', 'グループを選んでください', 'Select a group'), 'warn'); return; }
      data.identity = S.unitUser.dn;
      data.targets = $('#unit-attrs').value.split(/[,、\s]+/).filter(Boolean);
    }
    try {
      S.job = await api('POST', 'job-start', data);
      renderJob();
      pollJob();
      loadStatus();
    } catch (e) { toast(L('実行できません', 'Cannot run'), 'error', [e.message]); }
  }

  function pollJob() {
    clearTimeout(S.jobTimer);
    S.jobTimer = setTimeout(async () => {
      // 問い合わせが一度失敗しても止めない（続けて失敗したら、サーバーが終わったとみてやめる）
      try { S.job = await api('GET', 'job'); S.jobFail = 0; } catch (e) { if ((S.jobFail = (S.jobFail || 0) + 1) < 15) pollJob(); return; }
      renderJob();
      if (S.job.state === 'running') pollJob();
      else {
        loadStatus();
        if (S.job.state === 'error') {
          const title = { diff: L('全体実行に失敗しました', 'Full run failed'), check: L('点検に失敗しました', 'Check failed') }[S.job.kind] || L('評価に失敗しました', 'Evaluation failed');
          toast(title, 'error', [S.job.error]);
        }
      }
    }, 700);
  }

  // 全体実行の評価のしかたの説明
  const MODE_HELP = {
    Api: L('すべての式と入力を parseExpression（API）で評価します。保存した結果にない呼び出しが多いと時間がかかります（並列 8 本で 1 秒に約 8.7 回）。人数が多いときは、対象の OU で絞ってください。',
      'Evaluates every expression and input with parseExpression (the API). Many calls that are not in the saved results take time (about 8.7 calls/s with 8 in parallel). With many users, narrow them by OU.'),
    Sample: L('全員をローカルで評価（シミュレーション）し、式ごとに入力の形の違うものを選んで API でも評価します。サンプルがすべて一致した式は残りをシミュレーションの値にし、1 つでも違った式はすべて API で評価します。',
      'Evaluates everyone locally (simulation), then for each expression selects inputs of different shapes and evaluates them with the API too. If all samples of an expression match, the rest use the simulated values; if any differs, the whole expression is evaluated with the API.'),
    Simulate: L('全員をローカルで評価（シミュレーション）し、式ごとに少しだけ API でも評価して確かめます。違ったものは API の値を使い、警告を出します。シミュレーションできない式は API で評価します。式ごとのサンプル数を 0 にすると、API では確かめません。',
      'Evaluates everyone locally (simulation) and checks a few inputs per expression with the API. Any that differ use the API value, with a warning. Expressions that cannot be simulated are evaluated with the API. With 0 samples per expression, nothing is checked.'),
  };
  function renderModeHelp() {
    const m = $('#run-mode').value;
    $('#run-mode-help').textContent = MODE_HELP[m] || '';
    $('#run-sample').placeholder = m === 'Simulate' ? '5' : m === 'Sample' ? '20' : '';
    $('#run-sample').disabled = m === 'Api';
  }

  // 評価のまとめ（全体実行の結果）
  function evaluationText(e) {
    if (!e) return '';
    const mode = { Api: L('すべて API', 'all with the API'), Sample: L(`サンプルを API で確かめ、残りはシミュレーション（式ごとに最大 ${e.sampleSize} 件）`, `samples checked with the API, the rest simulated (up to ${e.sampleSize} per expression)`),
      Simulate: e.offline || !e.sampleSize ? L('シミュレーション（API では確かめない）', 'simulation (not checked with the API)') : L(`シミュレーション（式ごとに ${e.sampleSize} 件を API で確かめる）`, `simulation (${e.sampleSize} per expression checked with the API)`) }[e.mode] || e.mode;
    let s = L(`評価のしかた: ${mode}。式と入力の組み合わせ ${e.unique} 組のうち、保存した結果 ${e.cached}、シミュレーション ${e.simulated}、API ${e.api}`,
      `Evaluation: ${mode}. Of ${e.unique} expression and input combinations: ${e.cached} from saved results, ${e.simulated} simulated, ${e.api} by API`);
    if (e.mode !== 'Api' && e.sampled) s += L(`。サンプル ${e.sampled} 件のうち違ったもの ${e.mismatched} 件`, `. ${e.mismatched} of ${e.sampled} samples differed`);
    if (e.unsupported) s += L(`。シミュレーションできない組み合わせ ${e.unsupported} 組`, `. ${e.unsupported} combinations can't be simulated`);
    if ((e.problems || []).length) s += L(`（${[].concat(e.problems).join('、')}）`, ` (${[].concat(e.problems).join(', ')})`);
    return s;
  }

  // 属性の進み具合（単体テストと全体実行）
  const attrProgress = (p) => p && p.AttrTotal ? L(`（属性 ${p.AttrDone} / ${p.AttrTotal}）`, ` (attributes ${p.AttrDone} / ${p.AttrTotal})`) : '';

  function progressHtml(j) {
    const p = j.progress || {};
    const total = p.Total || 0, done = p.Done || 0;
    const attr = attrProgress(p);
    const pct = total ? Math.round(100 * done / total) : 0;
    const elapsed = (Date.now() - new Date(j.startedAt).getTime()) / 1000;
    return `<div><b>${esc(p.Phase || L('準備しています', 'Preparing'))}</b>${total ? ` ${done} / ${total} ${esc(p.Unit || L('人', 'users'))}` : ''}${attr}${p.Current ? ` <span class="muted">${esc(p.Current)}</span>` : ''}</div>
      <div class="progress${total ? '' : ' indet'}"><div style="width:${pct}%"></div></div>
      <div class="muted small">${L(`評価: API で ${p.Api || 0} 回、保存した結果を使って ${p.Cache || 0} 回、API を使わずに ${p.Local || 0} 回${p.Sim ? `、シミュレーションで ${p.Sim} 回` : ''}。経過 ${dur(elapsed)}`,
        `Evaluated: ${p.Api || 0} by API, ${p.Cache || 0} from saved results, ${p.Local || 0} without the API${p.Sim ? `, ${p.Sim} simulated` : ''}. Elapsed ${dur(elapsed)}`)}</div>`;
  }

  function renderJob() {
    const j = S.job;
    if (!j || j.state === 'none') return;
    const running = j.state === 'running';
    $('#unit-run').disabled = running; $('#run-start').disabled = running; $('#check-start').disabled = running;
    $$('.ctl-actions [data-action]').forEach((b) => { if (running) b.disabled = true; });
    if (j.kind === 'check') {
      $('#check-prog').innerHTML = running ? `<span class="spinner"></span>&nbsp;${esc((j.progress && j.progress.Phase) || L('点検しています', 'Checking'))}` : '';
      if (j.state === 'done' && $('#check-result').dataset.id !== j.id) renderCheck(j);
      else if (j.state === 'error') { const b = $('#check-result'); b.hidden = false; b.innerHTML = `<div class="err">${esc(j.error)}</div>`; }
    } else if (j.kind === 'user') {
      $('#unit-prog').innerHTML = running ? `<span class="spinner"></span>&nbsp;${esc((j.progress && j.progress.Phase) || L('評価しています', 'Evaluating'))}${attrProgress(j.progress)}` : '';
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
          ${allMode ? `<label class="check small"><input type="checkbox" id="unit-showall">${L('変わらない属性も表示', 'Show unchanged attributes too')}</label>` : ''}
          <span class="faint small">${L(`評価: API で ${st.api} 回（${st.apiSec} 秒${st.parallel > 1 && st.api > 1 ? `、並列 ${st.parallel} 本。時間は呼び出しごとの合計` : ''}）、保存した結果を使って ${st.cache} 回、API を使わずに ${st.local} 回。全体 ${st.sec} 秒`,
            `Evaluated: ${st.api} by API (${st.apiSec} s${st.parallel > 1 && st.api > 1 ? `, ${st.parallel} in parallel; the time is the sum of all calls` : ''}), ${st.cache} from saved results, ${st.local} without the API. Total ${st.sec} s`)}</span></div>
        ${(j.result.warnings || []).length ? `<ul class="warnings" style="margin:0 0 10px">${[].concat(j.result.warnings).map((w) => `<li>${esc(w)}</li>`).join('')}</ul>` : ''}
        ${(u.Attributes || []).length || ['Delete', 'OutOfScope'].includes(u.Category) ? '' : `<div class="dlg-warn" style="margin:0 0 10px">${L('変わったマッピングがないので、属性は評価していません。「評価する属性を足す」に属性名を入れるか、「すべてのマッピングを評価する」を選んでください。',
          'No mappings have changed, so no attributes were evaluated. Enter attribute names in "Add attributes", or select "Evaluate all mappings".')}</div>`}
        <div id="unit-detail">${V.userDetailHtml(u, { onlyChanges: allMode && !S.unitAll })}</div>
      </div>`;
    const cb = $('#unit-showall');
    if (cb) {
      cb.checked = S.unitAll;
      cb.onchange = () => { S.unitAll = cb.checked; $('#unit-detail').innerHTML = V.userDetailHtml(u, { onlyChanges: !S.unitAll }); };
    }
  }

  // スコープと上限の点検の結果
  function renderCheck(j) {
    const r = j.result || {};
    const box = $('#check-result');
    box.hidden = false;
    box.dataset.id = j.id;
    const n = V.checkCounts(r.checks);
    const head = L(`${esc(V.fmtTime(j.endedAt))} に点検。${esc(r.schema || '')}、AD のユーザー ${r.users} 人。エラー ${n.error}、警告 ${n.warning}（${n.total} 項目）。${r.sec} 秒`,
      `Checked ${esc(V.fmtTime(j.endedAt))}: ${esc(r.schema || '')}, ${r.users} AD users. ${n.error} errors and ${n.warning} warnings (${n.total} checks). ${r.sec} s`);
    const probe = r.probed ? '' : `<div class="muted small" style="margin-bottom:8px">${L('AD のスナップショットから調べました。OU とグループが AD にあるか、グループの入れ子は調べていません（スナップショットを使わずに起動すると調べます）。',
      "Checked from the AD snapshot. Whether the OUs and groups exist in AD and nested groups were not checked (they are checked when the Web UI is started without a snapshot).")}</div>`;
    box.innerHTML = `<div class="muted small" style="margin-bottom:8px">${head}</div>${probe}
      ${(r.warnings || []).length ? `<ul class="warnings" style="margin:0 0 10px">${[].concat(r.warnings).map((w) => `<li>${esc(w)}</li>`).join('')}</ul>` : ''}
      ${V.checksHtml(r.checks)}`;
  }

  function renderRun(j) {
    const r = j.result;
    $('#run-progress').hidden = true;
    const box = $('#run-result');
    box.dataset.id = j.id;
    const s = r.summary;
    const m = r.migration;
    const n = V.checkCounts(r.checks);
    const notes = [];
    if (n.error || n.warning) notes.push(L(`スコープと上限の点検: エラー ${n.error}、警告 ${n.warning}（レポートの「スコープと上限の点検」）`, `Scope and limits checks: ${n.error} errors, ${n.warning} warnings (see "Scope and limits checks" in the report)`));
    const group = r.objectType === 'Group';
    if (m && group) notes.push(L(`移行前の突き合わせ: Entra で同期しているグループ ${m.entraSynced} 個のうち、このルールで同期の対象になるのは ${m.matched} 個、対象にならないのは ${m.entraOnly} 個。Entra の今の値と違うグループ ${m.entraDiffUsers} 個。Entra にない（新しく作られる）グループ ${m.newUsers} 個。マッピングにないが Entra に値がある属性 ${m.unmapped} 個`,
      `Pre-migration comparison: of ${m.entraSynced} groups synced to Entra, ${m.matched} are synced by these rules and ${m.entraOnly} are not. ${m.entraDiffUsers} groups differ from Entra. ${m.newUsers} groups are not in Entra (they would be created). ${m.unmapped} attributes have values in Entra but no mapping`));
    else if (m) notes.push(L(`移行前の突き合わせ: Entra で同期しているユーザー ${m.entraSynced} 人のうち、このルールで同期の対象になるのは ${m.matched} 人、対象にならないのは ${m.entraOnly} 人。Entra の今の値と違うユーザー ${m.entraDiffUsers} 人。Entra にいない（新しく作られる）ユーザー ${m.newUsers} 人。マッピングにないが Entra に値がある属性 ${m.unmapped} 個`,
      `Pre-migration comparison: of ${m.entraSynced} users synced to Entra, ${m.matched} are synced by these rules and ${m.entraOnly} are not. ${m.entraDiffUsers} users differ from Entra. ${m.newUsers} users are not in Entra (they would be created). ${m.unmapped} attributes have values in Entra but no mapping`));
    box.innerHTML = `<div class="run-sum">
        <div class="run-links">
          <span class="muted">${L(`${esc(V.fmtTime(j.endedAt))} に作成。${group ? `AD のグループ ${s.Users} 個` : `AD のユーザー ${s.Users} 人`}${m ? '' : `、ルールの変更 ${r.schemaChanges} 件`}。評価: API で ${s.Api} 回、保存した結果を使って ${s.CacheHits} 回${s.Simulated ? `、シミュレーションで ${s.Simulated} 回` : ''}。${s.ElapsedSec} 秒`,
            `Created ${esc(V.fmtTime(j.endedAt))}. ${s.Users} AD ${group ? 'groups' : 'users'}${m ? '' : `, ${r.schemaChanges} rule ${r.schemaChanges === 1 ? 'change' : 'changes'}`}. Evaluated: ${s.Api} by API, ${s.CacheHits} from saved results${s.Simulated ? `, ${s.Simulated} simulated` : ''}. ${s.ElapsedSec} s`)}</span>
          <span class="spacer"></span>
          <a href="${esc(r.reportUrl)}" target="_blank" rel="noopener">${V.icon('link-external')}${L('レポートを新しいタブで開く', 'Open the report in a new tab')}</a>
          <a href="${esc(r.reportUrl.replace(/\.html$/, '.json'))}" target="_blank" rel="noopener">${V.icon('download')}JSON</a>
          <a href="${esc(r.reportUrl.replace(/\.html$/, '.csv'))}" target="_blank" rel="noopener">${V.icon('download')}CSV</a>
        </div>
        ${(r.warnings || []).length ? `<ul class="warnings" style="margin-top:8px">${[].concat(r.warnings).map((w) => `<li>${esc(w)}</li>`).join('')}</ul>` : ''}
        ${r.evaluation && r.evaluation.mode !== 'Api' ? `<div class="small" style="margin-top:4px">${esc(evaluationText(r.evaluation))}</div>` : ''}
        ${notes.map((t) => `<div class="small" style="margin-top:4px">${esc(t)}</div>`).join('')}
        <div class="muted small" style="margin-top:4px">${L('保存先', 'Saved to')}: ${esc(r.htmlPath)}</div>
      </div>
      <iframe class="report-frame" src="${esc(r.reportUrl)}" title="${esc(L('差分のレポート', 'Diff report'))}"></iframe>`;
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
  const MODES = { auto: ['device-desktop', L('表示の色: OS の設定に合わせる', 'Color mode: match the OS setting')], light: ['sun', L('表示の色: ライト', 'Color mode: light')], dark: ['moon', L('表示の色: ダーク', 'Color mode: dark')] };
  function renderMode() {
    const m = V.getColorMode(), b = $('#btn-mode');
    b.dataset.icon = MODES[m][0]; b.title = MODES[m][1] + L('（押すと切り替え）', ' (click to switch)'); b.setAttribute('aria-label', b.title);
    V.fillIcons(b.parentNode);
    $$('.report-frame').forEach((f) => { try { V.applyColorMode(m, f.contentDocument); } catch { /* なし */ } });
  }
  function cycleMode() {
    const order = ['auto', 'light', 'dark'];
    V.setColorMode(order[(order.indexOf(V.getColorMode()) + 1) % order.length]);
    renderMode();
  }

  // 表示の言語の切り替え（ボタンには、もう一方の言語の名前を出す）。選んだ言語は localStorage に保存して読み直す
  function bindLang() {
    const other = CSS_LANG === 'en' ? 'ja' : 'en';
    const b = $('#btn-lang');
    b.lang = other;
    b.addEventListener('click', () => {
      try { localStorage.setItem('css-lang', other); } catch { /* 保存できないときは切り替わらない */ }
      location.reload();
    });
  }

  function bind() {
    // 英語の文字を先に入れてから、アイコンを入れる（applyLang は文字だけを置き換えるので、順番が逆でもアイコンは残る）
    applyLang(document);
    document.title = L('Cloud Sync ステージング', 'Cloud Sync Staging');
    V.fillIcons(document);
    renderMode();
    bindLang();
    $('#btn-mode').addEventListener('click', cycleMode);
    $$('.ctl-actions [data-action]').forEach((b) => b.addEventListener('click', () => openAction(b.dataset.action)));
    $('#btn-refresh').addEventListener('click', () => {
      loadStatus();
      loadMappings();
      loadUsers().catch((e) => toast(K('ユーザーの一覧を読めません', 'Cannot load the user list', 'グループの一覧を読めません', 'Cannot load the group list'), 'error', [e.message]));
    });
    $$('.seg[data-kind]').forEach((b) => b.addEventListener('click', () => setKind(b.dataset.kind)));
    $('#btn-exit').addEventListener('click', openExit);
    $$('.tab').forEach((t) => t.addEventListener('click', () => showTab(t.dataset.tab)));
    $('#run-mode').addEventListener('change', renderModeHelp);
    renderModeHelp();
    $('#map-q').addEventListener('input', renderMapList);
    $('#map-changed').addEventListener('change', renderMapList);
    $('#map-items').addEventListener('click', (e) => {
      const it = e.target.closest('.mi');
      if (!it) return;
      if ($('#ed-expr').value !== (S.saved ?? '') && !confirm(L('保存していない変更があります。別のマッピングに移りますか？', 'You have unsaved changes. Move to another mapping?'))) return;
      selectMapping(it.dataset.target);
    });
    $('#ed-expr').addEventListener('input', () => { updateDirty(); scheduleEvaluate(); if (builder) builder.expressionChanged(); });
    $('#ed-bld-toggle').addEventListener('click', () => toggleBuilder());
    $('#ed-save').addEventListener('click', saveMapping);
    $('#ed-revert').addEventListener('click', revertMapping);
    $('#unit-run').addEventListener('click', () => startJob('user'));
    $('#run-start').addEventListener('click', () => startJob('diff'));
    $('#check-start').addEventListener('click', () => startJob('check'));
    dlg.addEventListener('cancel', (e) => { if ($('#dlg-ok') && $('#dlg-ok').disabled) e.preventDefault(); });
  }

  // 評価するオブジェクト（ユーザーかグループ）に合わせて、画面の文言を変える
  function applyKind() {
    const g = isGroupKind();
    $$('.seg[data-kind]').forEach((b) => { const on = b.dataset.kind === S.kind; b.classList.toggle('on', on); b.setAttribute('aria-pressed', String(on)); });
    $('#tab-unit-label').textContent = L('単体テスト', g ? 'Single-group test' : 'Single-user test');
    $('#unit-title').textContent = L('単体テスト', g ? 'Single-group test' : 'Single-user test');
    $('#unit-desc').textContent = K('ユーザー 1 人について、スコープ、紐付け、属性ごとの変更前後を調べます', 'Checks the scope, matching, and before and after values of each attribute for one user',
      'グループ 1 個について、スコープ、紐付け（SID）、属性ごとの変更前後を調べます。メンバーは、同期の対象になるメンバーで比べます', 'Checks the scope, matching (by SID), and before and after values of each attribute for one group. Members are compared by the members that are synced');
    $('#ed-sample-label').textContent = K('サンプルのユーザー', 'Sample user', 'サンプルのグループ', 'Sample group');
    $('#ed-save-note').textContent = K('作業フォルダーに保存します（同期ジョブには書き込みません）。AD の user と inetOrgPerson の両方のマッピングに同じ式を入れます', "Saves to the workspace folder (doesn't write to the sync job). Puts the same expression in both the AD user and inetOrgPerson mappings",
      '作業フォルダーに保存します（同期ジョブには書き込みません）。AD の group のマッピングに入れます', "Saves to the workspace folder (doesn't write to the sync job). Puts the expression in the AD group mapping");
    $('#unit-attrs').placeholder = K('評価する属性を足す（例: Department）', 'Add attributes (e.g. Department)', '評価する属性を足す（例: Member）', 'Add attributes (e.g. Member)');
    $('#run-desc').textContent = K('スコープに入りうる全員を評価し、差分のレポート（HTML、JSON、CSV）を作ります', 'Evaluates everyone who could be in scope and creates a diff report (HTML, JSON, CSV)',
      'スコープに入りうるグループをすべて評価し、差分のレポート（HTML、JSON、CSV）を作ります。メンバーを比べるため、スコープのユーザーも読みます', 'Evaluates all groups that could be in scope and creates a diff report (HTML, JSON, CSV). Users in scope are also read to compare members');
    const note = $('#check-kind-note');
    note.hidden = !g;
    note.textContent = g ? L('点検は、ユーザーのスコープ（OU とグループ）について行います。グループの点検（スコープに入る数、メンバーの多いグループ）は、グループの全体実行のレポートに入ります。',
      'The check covers the user scope (OUs and groups). Group checks (how many groups are in scope, groups with many members) are in the report of the full run for groups.') : '';
  }

  async function loadFirstUsers() {
    S.sample = null; S.unitUser = null;
    try {
      await loadUsers();
      const first = S.users.find((u) => u.before || u.after) || S.users[0];
      if (first) { S.sample = first; edPicker.set(first); S.unitUser = first; unitPicker.set(first); }
      evaluate();
    } catch (e) { toast(K('AD のユーザーを読めません', 'Cannot read AD users', 'AD のグループを読めません', 'Cannot read AD groups'), 'error', [e.message]); }
  }

  async function setKind(kind) {
    kind = kind === 'group' ? 'group' : 'user';
    if (kind === S.kind) return;
    if ($('#ed-expr').value !== (S.saved ?? '') && !confirm(L('保存していない変更があります。対象を切り替えますか？', 'You have unsaved changes. Switch the objects anyway?'))) return;
    S.kind = kind;
    try { sessionStorage.setItem('css-kind', kind); } catch { /* 保存できなくてもよい */ }
    applyKind();
    S.sel = null; S.saved = null; S.mappings = null; S.users = null;
    $('#ed-expr').value = '';
    $('#ed-result').innerHTML = '';
    $('#ed-scope').innerHTML = '';
    $('#unit-result').innerHTML = '';
    edPicker.reset(); unitPicker.reset();
    if (builder) builder.reset();
    await loadMappings();
    await loadFirstUsers();
  }

  let unitPicker = null;
  async function init() {
    bind();
    applyKind();
    edPicker = picker($('#ed-picker'), (u) => { S.sample = u; evaluate(); });
    unitPicker = picker($('#unit-picker'), (u) => { S.unitUser = u; });
    await loadStatus();
    await loadMappings();
    await loadFirstUsers();
    try {
      S.job = await api('GET', 'job');
      if (S.job.state === 'running') pollJob();
      else if (S.job.kind === 'check' && S.job.state === 'done') renderJob();
    } catch { /* なし */ }
    setInterval(tick, 1000);
    setInterval(() => { if (!S.ended && !document.hidden) loadStatus(); }, 15000);
  }
  init();
})();
