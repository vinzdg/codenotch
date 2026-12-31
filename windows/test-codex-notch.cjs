const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const assert = require('node:assert/strict');

const html = readFileSync(join(__dirname, 'codenotch/ui/notch.html'), 'utf8');
function section(start, end) {
  const from = html.indexOf(start), to = html.indexOf(end, from);
  assert.ok(from >= 0 && to > from, start);
  return html.slice(from, to);
}
function account(id, used, status = 'ok') {
  const windows = status === 'ok' ? [
    { id:'primary', label:'5 hours', used },
    { id:'secondary', label:'Weekly', used:0.28 },
    { id:'spark', label:'5 hours', used:0.05, group:'Spark' }
  ] : [];
  return { id, name:id === 'codex' ? 'Codex' : 'Codex (work)', enabled:true,
    snapshot:{ status, windows, note:'', fetched_at:windows.length ? Date.now() : 0 } };
}

// Run both notch.html views with a small DOM and the Tauri event and command boundary stubbed.
function view(rows, taskbarId) {
  const cells = {}, events = {}, requests = [], settled = [];
  const card = { innerHTML:'', querySelector:()=>null, classList:{
    contains:()=>card.shown, toggle:(_, on)=>{ card.shown = on; }
  }};
  const pill = { dataset:{}, querySelector(selector) {
    const id = selector.match(/data-p="([^"]+)"/)[1];
    const cell = cells[id] ??= {};
    return {
      setAttribute:(key, value)=>{ cell[key] = value; },
      querySelector:key=>cell[key] ??= { classList:{ toggle(){} }, setAttribute(k, v){ this[k] = v; } }
    };
  }};
  const ctx = vm.createContext({
    pill, card, document:{ getElementById:()=>card }, window:{ __CODENOTCH_TASKBAR_ITEM_ID__:taskbarId },
    CARD_ONLY:!!taskbarId, cardShownId:null, lastCardSize:'', placeCard(){}, reportHot(){}, fitNotch(){}, pinHtml:()=>'',
    hideCard(){ card.shown = false; }, setTimeout(){}, turnReading(){}, settle:id=>settled.push(id),
    HOLE:'', TRACK:'', INK:'', WATCH:'', AMPLE:'', showRemaining:false,
    esc:s=>s, textCopy:s=>s, pctText:v=>Math.round(v*100), meteredFraction:v=>v, tone:()=>'blue',
    usedCopy:w=>String(w.used), ui:()=>({title:s=>s, updated:age=>'Updated '+age, ago:m=>m+'m'}),
    async listen(event, fn){ events[event] = fn; },
    async invoke(command, args){
      if(command === 'get_codex_accounts') return rows;
      if(command === 'get_codex') return account('codex', 0.99).snapshot;
      if(command === 'refresh_ring'){ requests.push(args.provider); return true; }
    }
  });
  vm.runInContext([
    section('let usage={status:', '/* Which screen edge'),
    section('function workState(', '// The card follows the hovered cell'),
    section('const PRESS_MIN=', '// The reading has a layer'),
    "weeklyRing='inside'; activity=[{provider:'codex',state:'busy',name:'Default job'}];",
    section('function applyCodexAccounts(', "listen('cursor',"),
    section("invoke('get_codex')", "invoke('get_usage')"),
    section("// The taskbar's ids name", '</script>')
  ].join('\n'), ctx);
  return { ctx, card, cells, requests, settled, emit:(event,payload)=>events[event]({payload}) };
}
const ready = () => new Promise(resolve=>setImmediate(resolve));

test('Codex profiles share the slot and glyph, with separate rings, activity and refresh targets', async () => {
  const main = account('codex', 0.22), work = account('codex@work', 0.73);
  const {ctx, cells, settled, requests, emit} = view([main, work]);
  vm.runInContext("notchSlots=[{provider:'codex'}]; glyphs.codex={kind:'svg',svg:'<svg/>'};", ctx);
  await ready();
  assert.equal(ctx.pill.dataset.cells, 'codex:svg,codex@work:svg');
  assert.equal(cells.codex['.pct'].textContent, '22%');
  assert.equal(cells['codex@work']['.pct'].textContent, '73%');
  assert.equal(cells['codex@work']['aria-label'], 'Codex (work)');
  assert.match(cells.codex['svg.activity'].class, /arc-spin/);
  assert.notEqual(cells.codex['svg.activity'].innerHTML, '');
  assert.doesNotMatch(cells['codex@work']['svg.activity'].class, /arc-/);
  assert.equal(cells['codex@work']['svg.activity'].innerHTML, '');
  assert.match(cells['codex@work']['svg.ring'].innerHTML, /r="16"/);
  ctx.refreshRing('codex@work');
  ctx.refreshRing('codex');
  ctx.refreshRing('codex@missing');
  assert.deepEqual(requests, ['codex@work','codex']);
  emit('codex_accounts', [main, account('codex@work', 0, 'needsAuth')]);
  assert.deepEqual(settled, ['codex@work']);
  assert.equal(cells['codex@work']['.pct'].textContent, '—');
  assert.equal(cells.codex['.pct'].textContent, '22%');
});

test('An absent default and late startup responses cannot replace or revive an account', async () => {
  const main = account('codex', 0.22), work = account('codex@work', 0.73);
  const {ctx, emit} = view([main]);
  emit('codex_accounts', [account('codex', 0, 'absent'), work]);
  await ready();
  emit('codex', main.snapshot);
  assert.equal(ctx.codexCells().length, 1);
  assert.equal(ctx.codexCells()[0].id, work.id);
  emit('codex_accounts', [{...work, enabled:false}]);
  assert.equal(ctx.codexCells().length, 0);
});

test('Notch hover keeps a throttled profile separate and closes on removal', async () => {
  const main = account('codex', 0.22), work = account('codex@work', 0, 'backoff');
  work.snapshot.note = 'Rate limited';
  const {ctx, card, emit} = view([main, work]);
  await ready();
  vm.runInContext("hoverId='codex@work'; card.shown=true; renderCard();", ctx);
  assert.match(card.innerHTML, /Codex \(work\).*Rate limited/s);
  assert.doesNotMatch(card.innerHTML, /Default job|22%/);
  emit('codex_accounts', [main]);
  assert.equal(card.shown, false);
  assert.equal(card.innerHTML, '');
});

test('Taskbar hover resolves the exact item, clears disabled accounts and never substitutes Claude', async () => {
  const main = account('codex', 0.22), work = account('codex@work', 0.73);
  const {card, emit} = view([main, work], work.id);
  await ready();
  assert.match(card.innerHTML, /Codex \(work\).*Updated 0m.*73%.*Spark/s);
  assert.doesNotMatch(card.innerHTML, /Default job|22%/);
  emit('codex_accounts', [main, {...work, enabled:false}]);
  assert.equal(card.innerHTML, '');
  assert.equal(card.shown, false);
  emit('taskbar_hover_item', main.id);
  assert.match(card.innerHTML, /22%.*Default job/s);
  assert.equal(card.shown, true);
  emit('taskbar_hover_item', 'codex@missing');
  assert.equal(card.innerHTML, '');
});
