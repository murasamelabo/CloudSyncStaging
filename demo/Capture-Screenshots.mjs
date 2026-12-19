// 記事用のスクリーンショット（PNG、2 倍の解像度）を撮り、式ビルダーが作る式を parseExpression が受け付けるかも確かめる。
// 使い方: Start-CssWebUI -NoBrowser で起動しておき、node Capture-Screenshots.mjs <Web UI の URL> <出力フォルダー>
//   - Node.js 22 以降と Microsoft Edge が要る（ヘッドレスの Edge を CDP で動かす）
//   - 同期ジョブが一時停止していて、作業フォルダーがステージング中でないこと（一時停止していなければ、書き込みを避けるため中止する）
//   - Graph には書き込まない。ステージング開始は一時停止を省き、式は作業フォルダーの schema-proposed.json に保存するだけ。反映と取り消しはダイアログを開いて閉じるだけ
//   - 環境変数: SKIP_CHECK=1 で式の確認を省く。RESUME=1 で保存までの手順を飛ばす（ステージング中の作業フォルダーで続きから撮る）
//   - サンプルのユーザーは cs-user01（demo/New-CssDemoAdData.ps1 で作るユーザー）
//   - 環境変数 CSS_SHOT_LANG=en で、画面を英語にして撮る（既定は ja。ブラウザーに保存する表示の言語を、撮る前に設定する）
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const [, , URL_, OUT] = process.argv;
const EDGE = process.env.EDGE_PATH || 'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe';
const DPORT = 9334, W = 1280, H = 800;
const SHOT_LANG = process.env.CSS_SHOT_LANG === 'en' ? 'en' : 'ja';
fs.mkdirSync(OUT, { recursive: true });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const edge = spawn(EDGE, ['--headless=new', `--remote-debugging-port=${DPORT}`, `--user-data-dir=${path.join(OUT, 'profile')}`,
  '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--disable-sync', `--window-size=${W},${H}`, '--lang=ja-JP', 'about:blank'], { stdio: 'ignore' });
let target;
for (let i = 0; i < 60 && !target; i++) {
  try { target = (await (await fetch(`http://127.0.0.1:${DPORT}/json/list`)).json()).find((t) => t.type === 'page'); } catch { }
  if (!target) await sleep(300);
}
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r, { once: true }));
let seq = 0; const pending = new Map();
ws.addEventListener('message', (e) => { const m = JSON.parse(e.data); if (m.id && pending.has(m.id)) { const p = pending.get(m.id); pending.delete(m.id); m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result); } });
const send = (method, params = {}) => new Promise((res, rej) => { const id = ++seq; pending.set(id, { res, rej }); ws.send(JSON.stringify({ id, method, params })); });
const ev = async (expr) => { const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }); if (r.exceptionDetails) throw new Error((r.exceptionDetails.exception && r.exceptionDetails.exception.description) || r.exceptionDetails.text); return r.result.value; };
async function waitFor(expr, sec = 120) { const end = Date.now() + sec * 1000; while (Date.now() < end) { if (await ev(expr).catch(() => false)) return; await sleep(300); } throw new Error('待ちきれません: ' + expr); }
const log = (...a) => console.log(new Date().toLocaleTimeString('ja-JP'), ...a);

async function shot(name, sel, pad = 8) {
  // 通知（右下のトースト）は消してから撮る
  await ev(`document.querySelectorAll('.toast').forEach((t) => t.remove()); 1`);
  await sleep(400);
  const p = { format: 'png' };
  if (sel) {
    // clip はページの座標（スクロールを足す）
    const r = await ev(`(() => { const e = document.querySelector(${JSON.stringify(sel)}); const r = e.getBoundingClientRect(); return [r.x + scrollX, r.y + scrollY, r.width, r.height]; })()`);
    p.clip = { x: Math.max(0, r[0] - pad), y: Math.max(0, r[1] - pad), width: r[2] + pad * 2, height: r[3] + pad * 2, scale: 1 };
    p.captureBeyondViewport = true;
  }
  const { data } = await send('Page.captureScreenshot', p);
  fs.writeFileSync(path.join(OUT, name), Buffer.from(data, 'base64'));
  log('shot', name);
}
const click = (sel) => ev(`document.querySelector(${JSON.stringify(sel)}).click()`);
const scrollTo = (sel, block = 'start') => ev(`document.querySelector(${JSON.stringify(sel)}).scrollIntoView({block:'${block}'}); window.scrollBy(0, -12); 1`);
const tokenHdr = `{ 'X-Css-Token': document.querySelector('meta[name=css-token]').content, 'Content-Type': 'application/json' }`;
const apiGet = (n) => ev(`fetch('/api/${n}', { headers: ${tokenHdr} }).then(r => r.json())`);
const apiPost = (n, d) => ev(`fetch('/api/${n}', { method: 'POST', headers: ${tokenHdr}, body: JSON.stringify(${JSON.stringify(d)}) }).then(async r => ({ status: r.status, body: await r.json() }))`);
const evalDone = `!!document.querySelector('#ed-result .res-grid') && !document.querySelector('#ed-scope .spinner') && document.querySelector('#ed-result .res-grid').style.opacity === ''`;
// 式ビルダーの操作（DOM の値を変えてイベントを送る）
const B = {
  fn: (n) => ev(`(() => { const f = document.querySelector('#bld-fn'); f.value = ${JSON.stringify(n)}; f.dispatchEvent(new Event('change', { bubbles: true })); })()`),
  mode: (i, m) => ev(`(() => { const s = document.querySelector('#ed-builder select[data-i="${i}"][data-f="mode"]'); s.value = ${JSON.stringify(m)}; s.dispatchEvent(new Event('change', { bubbles: true })); })()`),
  val: (i, v, f = 'val') => ev(`(() => { const e = document.querySelector('#ed-builder .arg-val [data-i="${i}"][data-f="${f}"]'); e.value = ${JSON.stringify(v)}; e.dispatchEvent(new Event(e.tagName === 'SELECT' ? 'change' : 'input', { bubbles: true })); })()`),
  out: () => ev(`document.querySelector('#bld-out').textContent`),
};

try {
  await send('Page.enable'); await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', { width: W, height: H, deviceScaleFactor: 2, mobile: false });
  // スクロールバーは幅を取らないようにする（撮る範囲がずれないように）
  await send('Page.addScriptToEvaluateOnNewDocument', { source: `addEventListener('DOMContentLoaded', () => { const st = document.createElement('style'); st.textContent = 'html { scrollbar-width: none; }'; document.head.appendChild(st); });` });
  await send('Page.addScriptToEvaluateOnNewDocument', { source: `try { localStorage.setItem('css-lang', '${SHOT_LANG}'); } catch {}` });
  await send('Page.navigate', { url: URL_ });
  await waitFor(`document.readyState === 'complete' && document.querySelector('#job-state') && !document.querySelector('#job-state').textContent.includes('…')`, 30);
  await waitFor(`document.querySelectorAll('#map-items .mi').length > 10`, 60);
  await waitFor(evalDone, 90);
  await sleep(1000);
  const RESUME = process.env.RESUME === '1';
  if (!RESUME) {
  await shot('01-top.png');

  // ① ステージング開始（ジョブはすでに止まっているので、一時停止は送らない）
  const st = await apiGet('status');
  if (st.job.code !== 'Paused') throw new Error('ジョブが止まっていません。書き込みを避けるため中止します: ' + st.job.code);
  await click('[data-action=start]');
  await waitFor(`!!document.querySelector('dialog[open] #dlg-ok')`, 30); await sleep(800);
  await shot('02-start-dialog.png', 'dialog[open]', 0);
  await click('#dlg-ok');
  await waitFor(`fetch('/api/status', { headers: ${tokenHdr} }).then(r => r.json()).then(s => !!s.staging && s.staging.status === 'Staging' && !document.querySelector('dialog[open]'))`, 120);
  await waitFor(evalDone, 90);
  await sleep(2500);
  await shot('03-staging.png');

  // ② 式ビルダーで Department の式を作る: Join(" ", Trim([department]), "(staged)")
  await click('#ed-bld-toggle');
  await B.fn('Join');
  await B.mode(1, 'cur');
  await B.mode(2, 'str');
  await B.val(2, '(staged)');
  log('builder', await B.out());
  await shot('04-builder.png', '#map-edit', 0);
  await click('#bld-replace');
  await waitFor(evalDone, 90); await sleep(800);
  await click('#ed-bld-toggle');
  await shot('05-builder-applied.png', '#map-edit', 0);
  // IIF と比較（入れずにダイアログの中身だけ撮る）
  await click('#ed-bld-toggle');
  await B.fn('IIF');
  await B.val(0, '<>', 'op'); await B.val(0, '営業部', 'cmpVal');
  await B.val(1, '営業部以外'); await B.mode(2, 'cur');
  log('builder', await B.out());
  await shot('05c-builder-iif.png', '#ed-builder', 6);
  await click('#ed-bld-toggle');

  // ③ 保存（作業フォルダーの schema-proposed.json だけ。ジョブには送らない）
  await click('#ed-save');
  await waitFor(`document.querySelector('#ed-changes').textContent.includes('Department')`, 60); await sleep(1500);
  await scrollTo('#ed-changes', 'end');
  await shot('06-saved.png');
  }

  // 式ビルダーが作る式を、サービスの parseExpression が受け付けるか（保存しない評価だけ）
  const users = (await apiGet('users')).users;
  const u1 = users.find((u) => u.sam === 'cs-user01') || users[0];
  const cases = [
    'Trim([department])', 'Join(" ", Trim([department]), "(staged)")', 'Append([sAMAccountName], "-ext")', 'Left([givenName], 1)', 'Mid([employeeID], 2, 3)',
    'Replace([mail], "@contoso.example", , , "@fabrikam.example", , )', 'Replace([department], , "部$", , "", , )', 'ToLower([mail])', 'ToUpper([c], "ja-JP")',
    'StripSpaces([displayName])', 'NormalizeDiacritics([givenName])', 'Word([displayName], 1, " ")', 'InStr([mail], "@")', 'InStr([mail], "@", 1)',
    'IIF([department]="営業部", "Sales", Trim([department]))', 'Switch(Trim([department]), "Other", "営業部", "Sales", "情報システム部", "IT")',
    'Coalesce([mail], [userPrincipalName])', 'IsPresent([mail])', 'IsNullOrEmpty([title])', 'IsNull([title])', 'IsString([employeeID])', 'Not([accountDisabled])',
    'CBool([accountDisabled])', 'IIF([c]<>"JP", "海外", "国内")', 'IgnoreFlowIfNullOrEmpty([department])', 'IIF(IsPresent([employeeID]), [employeeID], Error("employeeID がありません"))', 'IIF([c]="JP", Error("JP です"), "ok")',
    'Item([proxyAddresses], 1)', 'Count([proxyAddresses])', 'RemoveDuplicates([proxyAddresses])', 'Split([proxyAddresses], ",")', 'CStr([employeeID])',
    'FormatDateTime(DateFromNum([pwdLastSet]), "RoundtripKind", , "yyyy-MM-dd")', 'DateFromNum([accountExpires])', 'DNComponent([manager], 1)', 'BitAnd([userAccountControl], 2)',
    'ConvertToBase64([employeeID])', 'ConvertFromBase64(ConvertToBase64([employeeID]), Unicode)', 'ConvertToUTF8Hex([cn])', 'StringFromSID([objectSid])',
    'Append([department], "say \\"hi\\" \\\\ ok")',
  ];
  const results = [];
  if (process.env.SKIP_CHECK === '1') cases.length = 0;
  for (const expr of cases) {
    const r = await apiPost('evaluate', { target: 'Department', expression: expr, identity: u1.dn });
    const a = (r.body && r.body.row) || {};
    results.push({ expr, status: r.status, after: a.After, error: a.AfterError || (r.body && r.body.error) || null, missing: r.body && r.body.missing });
    log(r.status, expr, '→', JSON.stringify(a.After), a.AfterError || (r.body && r.body.error) || '');
  }
  fs.writeFileSync(path.join(OUT, 'builder-check.json'), JSON.stringify({ user: u1.sam, results }, null, 2));

  // ④ 単体テスト
  await click('.tab[data-tab=unit]');
  await sleep(500);
  const prev = (await apiGet('job')).id || '';
  await click('#unit-run');
  await waitFor(`fetch('/api/job', { headers: ${tokenHdr} }).then(r => r.json()).then(j => !!j.id && j.id !== ${JSON.stringify(prev)} && j.state !== 'running')`, 300);
  await sleep(2000);
  await shot('07-unit.png');

  // ⑤ 全体実行（レポートを画面の中に開く）
  await click('.tab[data-tab=run]');
  await sleep(500);
  const prev2 = (await apiGet('job')).id || '';
  await click('#run-start');
  await waitFor(`fetch('/api/job', { headers: ${tokenHdr} }).then(r => r.json()).then(j => !!j.id && j.id !== ${JSON.stringify(prev2)} && j.state !== 'running')`, 600);
  await sleep(4000);
  await shot('08-run.png');
  await scrollTo('.report-frame');
  await sleep(800);
  await shot('09-report.png');

  // ⑥ 反映と取り消しの確認ダイアログ（開いて、キャンセルする）
  await ev('window.scrollTo(0, 0)');
  await click('[data-action=publish]');
  await waitFor(`!!document.querySelector('dialog[open] #dlg-ok')`, 60); await sleep(1000);
  await shot('10-publish-dialog.png', 'dialog[open]', 0);
  await click('#dlg-cancel'); await sleep(500);
  await click('[data-action=undo]');
  await waitFor(`!!document.querySelector('dialog[open] #dlg-ok')`, 60); await sleep(1000);
  await shot('11-undo-dialog.png', 'dialog[open]', 0);
  await click('#dlg-cancel'); await sleep(500);
  log('done');
}
catch (e) {
  console.error('ERROR', e.message);
  try { await shot('error.png'); } catch { }
  process.exitCode = 1;
}
finally {
  ws.close();
  edge.kill();
}
