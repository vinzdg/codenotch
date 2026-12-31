const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const vm = require('node:vm');

const html = readFileSync(join(__dirname, 'codenotch/ui/settings.html'), 'utf8');
const section = (start, end) => html.slice(html.indexOf(start), html.indexOf(end, html.indexOf(start)));
const source = [
  section('const BRIDGE =', '/* Text the scripts draw'),
  section('/* ---- providers ', '/* ---- a boolean'),
  section('/* ---- Accounts: which providers', 'let taskbarAppearanceMode'),
  "uiLang = 'pt-BR'; notchSlots = slots; options = [{id:'codex'}, {id:'cursor'}, {id:'glm'}];",
].join('\n');

function profile(id, status, backoff_until = 0) {
  const name = id === 'codex' ? 'Codex' : 'Codex (' + id.split('@')[1] + ')';
  return { id, name, enabled: status !== 'disabled', snapshot: { status, backoff_until } };
}

// Exercise the account rows, switches and click handlers with only the Tauri bridge and DOM stubbed.
async function settings(accounts, providers = ['codex']) {
  const calls = [], errors = [], messages = [], nodes = {};
  let watch;
  // Hidden, as nothing is laid out here: the rows are drawn without sliding.
  const node = id => nodes[id] ||= {
    hidden: true,
    addEventListener(event, handler) { this[event] = handler; },
    showModal() { this.open = true; }, close() { this.open = false; }, focus() {},
  };
  const api = {
    get_codex_accounts: () => accounts,
    get_codex_auth: () => ({ status: 'idle' }),
    get_notch_slots: () => providers.map(provider => ({ provider })),
    rescan_codex_accounts: () => accounts,
    set_codex_account_enabled: ({ id, enabled }) => {
      accounts = accounts.map(a => a.id === id ? profile(id, enabled ? 'ok' : 'disabled') : a);
    },
    set_notch_slots() {},
  };
  const invoke = async (command, args) => {
    calls.push({ command, ...args });
    return api[command](args);
  };
  const page = vm.createContext({
    document: { getElementById: node }, window: { __TAURI__: { core: { invoke } } },
    toast: text => messages.push(text), strip: text => errors.push(text), slots: providers.map(provider => ({ provider })),
    setTimeout(fn) { watch = fn; return 1; }, clearTimeout() { watch = undefined; },
  });
  vm.runInContext(source, page);
  await page.refreshCodex();
  return {
    api, calls, errors, messages, page, node,
    get on() { return node('acc-on').innerHTML; },
    get off() { return node('acc-off').innerHTML; },
    click(id) {
      return this.action(id ? '[data-codex]' : '[data-codex-rescan]', { codex: id });
    },
    async action(selector, dataset = {}) {
      node('pane-accounts').click({ target: { closest: s => s === selector ? { dataset } : null } });
      await new Promise(setImmediate);
    },
    async submit(name) {
      node('codex-name').value = name;
      node('codex-form').submit({ preventDefault() {} });
      await new Promise(setImmediate);
    },
    get watch() { return watch; },
  };
}

test('Settings can rescan without a default login and keeps new Codex profiles off until enabled', async () => {
  const absent = profile('codex', 'absent');
  const view = await settings([absent]);
  assert.match(view.on, /Perfis do Codex.*Buscar novamente.*Adicionar uma conta Codex.*Adicionar…/);
  assert.doesNotMatch(view.on + view.off, /data-codex="codex"/);
  view.api.rescan_codex_accounts = () => [absent, profile('codex@work', 'disabled')];
  await view.click();
  assert.match(view.on, /Perfis do Codex.*Codex \(work\).*aria-checked="false".*Monitoramento pausado/);
  assert.doesNotMatch(view.off, /Codex/);
  assert.deepEqual(view.messages, ['1 perfil novo encontrado']);
  assert.deepEqual(view.calls.map(c => c.command), ['get_codex_accounts', 'rescan_codex_accounts']);
});

test('Settings keeps each Codex status separate and disables only the selected profile', async () => {
  const view = await settings([profile('codex', 'needsAuth'), profile('codex@work', 'stale', Date.now() + 60000)]);
  assert.match(view.on, /não autenticado/);
  assert.match(view.on, /consultas limitadas/);
  await view.click('codex');
  assert.match(view.on, /aria-checked="false" data-codex="codex"/);
  assert.match(view.on, /data-codex="codex@work"/);
  await view.click('codex@work');
  assert.match(view.on, /aria-checked="false" data-codex="codex@work"/);
  assert.doesNotMatch(view.off, /data-codex/);
  assert.deepEqual(view.calls.filter(c => c.command.startsWith('set_')), [
    { command:'set_codex_account_enabled', id:'codex', enabled:false },
    { command:'set_codex_account_enabled', id:'codex@work', enabled:false },
  ]);
});

test('An extra can enable the original Codex slot without a default or a new slot ID', async () => {
  const view = await settings([profile('codex', 'absent'), profile('codex@2', 'disabled')], ['cursor']);
  await view.click('codex@2');
  assert.match(view.on, /aria-checked="true" data-codex="codex@2"/);
  const slots = view.calls.find(c => c.command === 'set_notch_slots').slots;
  assert.deepEqual(Array.from(slots, s => s.provider), ['codex', 'cursor']);
  await view.click('codex@2');
  assert.deepEqual(Array.from(view.calls.at(-1).slots, s => s.provider), ['cursor']);
});

test('A rejected toggle does not enable the Codex slot or expose unescaped profile names', async () => {
  const view = await settings([{ ...profile('codex@2', 'disabled'), name:'<img src=x>' }], ['cursor']);
  view.api.set_codex_account_enabled = () => { throw new Error('Unknown Codex account'); };
  await view.click('codex@2');
  assert.match(view.on, /&lt;img src=x&gt;/);
  assert.doesNotMatch(view.on, /<img/);
  assert.deepEqual(view.errors, ['Unknown Codex account']);
  assert.equal(view.calls.some(c => c.command === 'set_notch_slots'), false);
});

test('A delayed Settings read cannot resurrect a profile removed by a newer event', async () => {
  const view = await settings([profile('codex@old', 'ok')]);
  const pending = view.page.refreshCodex();
  view.page.receiveCodex([profile('codex@new', 'disabled')]);
  await pending;
  assert.doesNotMatch(view.on + view.off, /codex@old/);
  assert.match(view.on, /codex@new/);
});

test('Rescan counts only newly found paused extras, even if the broadcast arrives first', async () => {
  const old = profile('codex@old', 'disabled');
  const view = await settings([old], ['cursor']);
  view.api.rescan_codex_accounts = () => {
    const rows = [old, profile('codex', 'disabled'), profile('codex@a', 'disabled'),
      profile('codex@b', 'disabled'), profile('codex@active', 'ok')];
    view.page.receiveCodex(rows);
    return rows;
  };
  await view.click();
  await view.click();
  assert.deepEqual(view.messages, ['2 perfis novos encontrados', 'Busca concluída']);
  assert.match(view.on, /Perfis do Codex.*codex@old.*codex@a.*codex@b.*codex@active/);
  assert.doesNotMatch(view.off, /Codex/);
});

test('Adding opens a name field, waits for the browser, then reads back the enabled account and slot', async () => {
  const view = await settings([], ['cursor']);
  view.api.add_codex_account = () => {};
  view.api.get_codex_auth = () => ({ status:'waiting', profile_id:'codex@my-team' });
  await view.action('[data-codex-add]');
  assert.equal(view.node('codex-dialog').open, true);
  view.node('codex-name').value = 'My Team';
  view.page.receiveCodex([]);
  assert.equal(view.node('codex-name').value, 'My Team');
  await view.submit('My Team');
  assert.equal(view.node('codex-dialog').open, false);
  assert.deepEqual(view.calls[1], { command:'add_codex_account', name:'My Team' });
  assert.match(view.on, /data-codex-cancel>Cancelar.*Codex \(my-team\) · Abrindo o navegador…/);
  assert.doesNotMatch(view.on, /data-codex-add/);
  view.api.get_codex_auth = () => ({ status:'waiting', profile_id:'codex@my-team', opened:true });
  await view.watch();
  assert.match(view.on, /Codex \(my-team\) · Continue no navegador e entre com a conta deste perfil\./);
  await view.submit('Another');
  assert.equal(view.calls.filter(c => c.command === 'add_codex_account').length, 1);
  view.api.get_codex_auth = () => ({ status:'complete', profile_id:'codex@my-team' });
  view.api.get_codex_accounts = () => [profile('codex@my-team', 'ok')];
  view.api.get_notch_slots = () => [{ provider:'cursor' }, { provider:'codex' }];
  await view.watch();
  assert.equal(view.watch, undefined);
  assert.match(view.on, /aria-checked="true" data-codex="codex@my-team".*Conectado<\/div><div class="acct-detail codex-outcome" role="status">Login concluído\./);
  assert.equal(view.on.match(/Login concluído/g).length, 1);
  assert.doesNotMatch(view.on, /data-codex-cancel|codex-progress/);
  assert.equal(view.calls.some(c => c.command.startsWith('set_')), false);
});

test('Invalid and duplicate names and a missing CLI leave the form open with actionable errors', async () => {
  const view = await settings([]);
  await view.action('[data-codex-add]');
  for(const [code, expected] of [
    ['invalid', /1 a 64.*Espaços viram hífens/],
    ['duplicate', /Já existe um perfil com esse nome/],
    ['missingCli', /Codex CLI não encontrado.*npm i -g @openai\/codex/],
    ['unexpected diagnostic', /^Não foi possível entrar no Codex\. Tente novamente\.$/],
  ]){
    view.api.add_codex_account = () => { throw code; };
    await view.submit('Work');
    assert.match(view.node('codex-error').textContent, expected);
    assert.equal(view.node('codex-dialog').open, true);
    assert.equal(view.node('codex-submit').disabled, false);
    assert.equal(view.watch, undefined);
  }
  view.node('codex-dismiss').click();
  assert.equal(view.node('codex-dialog').open, false);
});

test('Every extra, signed in or not, offers sign-in again, never the default, and the browser login can be cancelled', async () => {
  const view = await settings([profile('codex', 'needsAuth'), profile('codex@2', 'needsAuth'),
    profile('codex@3', 'ok'), profile('codex@4', 'disabled')]);
  assert.equal(view.on.match(/data-codex-sign-in/g).length, 3);
  assert.doesNotMatch(view.on, /data-codex-sign-in="codex"/);
  for(const id of ['codex@2', 'codex@3', 'codex@4']){
    assert.match(view.on, new RegExp('data-codex-sign-in="' + id + '">Entrar novamente'));
  }
  view.api.connect_codex_account = () => {};
  view.api.get_codex_auth = () => ({ status:'waiting', profile_id:'codex@2' });
  await view.action('[data-codex-sign-in]', { codexSignIn:'codex@2' });
  assert.deepEqual(view.calls[1], { command:'connect_codex_account', id:'codex@2' });
  assert.doesNotMatch(view.on, /data-codex-sign-in="codex@2"/);
  assert.match(view.on, /data-codex-sign-in="codex@3" disabled/);
  view.api.cancel_codex_login = () => {};
  await view.action('[data-codex-cancel]');
  assert.equal(view.calls.at(-1).command, 'cancel_codex_login');
  view.api.get_codex_auth = () => ({ status:'cancelled', profile_id:'codex@2' });
  await view.watch();
  assert.equal(view.watch, undefined);
  assert.match(view.on, /data-codex-sign-in="codex@2">Entrar novamente.*não autenticado<\/div><div class="acct-detail codex-outcome" role="status">Login cancelado\./);
});

test('Profiles signed in to the same account name each other until one signs in again', async () => {
  const same = (a, ids) => ({ ...a, same_as:ids });
  const view = await settings([same(profile('codex', 'ok'), ['codex@2']), same(profile('codex@2', 'ok'), ['codex']),
    same({ ...profile('codex@3', 'ok'), name:'<b>3</b>' }, ['codex@gone']), profile('codex@4', 'ok')]);
  const rows = view.on.split(/<div (?:data-key="[^"]*" )?class="acct(?: off)?"[^>]*>/).filter(r => r.includes('data-codex="'));
  const row = id => rows.find(r => r.includes('data-codex="' + id + '"'));
  assert.doesNotMatch(row('codex'), /codex-same|Mesma conta/);
  assert.match(row('codex@2'), /data-codex-sign-in="codex@2">Entrar novamente.*Conectado<\/div><div class="acct-detail codex-same">Mesma conta que Codex\. Entre novamente com outra conta\.<\/div>/);
  assert.match(row('codex@3'), /Mesma conta que codex@gone\. Entre novamente/);
  assert.doesNotMatch(row('codex@4'), /codex-same/);
  assert.doesNotMatch(view.on, /<b>/);
  view.page.receiveCodex([profile('codex', 'ok'), profile('codex@2', 'ok')]);
  assert.doesNotMatch(view.on, /codex-same|Mesma conta/);
});

test('Signing an extra in again answers in its own row at once, follows the browser, then reports there', async () => {
  const same = (a, ids) => ({ ...a, same_as:ids });
  const pair = () => [same(profile('codex', 'ok'), ['codex@2']), same(profile('codex@2', 'ok'), ['codex'])];
  const view = await settings(pair());
  const rows = () => view.on.split(/<div (?:data-key="[^"]*" )?class="acct(?: off)?"[^>]*>/);
  const row = id => rows().find(r => r.includes('data-codex="' + id + '"'));
  const addRow = () => rows().find(r => r.includes('Adicionar uma conta Codex'));
  let release;
  view.api.connect_codex_account = () => new Promise(resolve => { release = resolve; });
  view.api.get_codex_auth = () => ({ status:'waiting', profile_id:'codex@2', opened:false });
  await view.action('[data-codex-sign-in]', { codexSignIn:'codex@2' });
  // Before Rust has answered, the clicked row says what is happening and holds Cancel.
  assert.match(row('codex@2'), /data-codex-cancel disabled>Cancelar.*<div class="acct-detail codex-progress" role="status"><span class="spin" aria-hidden="true" style="animation-delay:-\d+ms"><\/span><span>Abrindo o navegador…<\/span>/);
  assert.doesNotMatch(row('codex@2'), /Mesma conta|data-codex-sign-in|Conectado/);
  assert.match(row('codex'), /aria-checked="true" data-codex="codex" aria-label="Codex" disabled/);
  assert.match(addRow(), /data-codex-add disabled>/);
  assert.doesNotMatch(addRow(), /codex-message|data-codex-cancel/);
  release();
  await new Promise(setImmediate);
  assert.match(row('codex@2'), /data-codex-cancel>Cancelar/);
  view.api.get_codex_auth = () => ({ status:'waiting', profile_id:'codex@2', opened:true });
  await view.watch();
  assert.match(row('codex@2'), /<span>Continue no navegador e entre com a conta deste perfil\.<\/span>/);
  // Signed in with the same account again: the row says both, so the next step is plain.
  view.api.get_codex_auth = () => ({ status:'complete', profile_id:'codex@2', opened:true });
  view.api.get_codex_accounts = pair;
  await view.watch();
  assert.equal(view.watch, undefined);
  assert.match(row('codex@2'), /data-codex-sign-in="codex@2">Entrar novamente.*Conectado<\/div><div class="acct-detail codex-outcome" role="status">Login concluído\.<\/div><div class="acct-detail codex-same">Mesma conta que Codex\./);
  assert.doesNotMatch(row('codex'), /Mesma conta|Login concluído/);
  // Another account clears the reminder; the outcome stays until Settings closes.
  view.page.receiveCodex([profile('codex', 'ok'), profile('codex@2', 'ok')]);
  assert.doesNotMatch(view.on, /Mesma conta/);
  await view.page.watchCodexLogin();
  view.page.renderAccounts();
  assert.match(row('codex@2'), /Login concluído\./);
});

test('Settings opened during a sign-in follows it in the row, and one opened after it shows no old outcome', async () => {
  const during = await settings([profile('codex@2', 'ok')]);
  during.api.get_codex_auth = () => ({ status:'waiting', profile_id:'codex@2', opened:true });
  await during.page.watchCodexLogin();
  assert.match(during.on, /data-codex-cancel>Cancelar.*Continue no navegador/);
  const after = await settings([profile('codex@2', 'ok')]);
  after.api.get_codex_auth = () => ({ status:'cancelled', profile_id:'codex@2' });
  await after.page.watchCodexLogin();
  assert.doesNotMatch(after.on, /Login cancelado|codex-outcome|codex-message/);
  assert.match(after.on, /data-codex-sign-in="codex@2">Entrar novamente/);
});

test('A sign-in that could not start leaves the row as it was and says why', async () => {
  const view = await settings([profile('codex@2', 'ok')]);
  view.api.connect_codex_account = () => { throw 'unavailable'; };
  await view.action('[data-codex-sign-in]', { codexSignIn:'codex@2' });
  assert.deepEqual(view.errors, ['Perfil do Codex indisponível. Busque os perfis e tente novamente.']);
  assert.match(view.on, /data-codex-sign-in="codex@2">Entrar novamente/);
  assert.doesNotMatch(view.on, /codex-progress|data-codex-cancel/);
  view.api.connect_codex_account = () => { throw 'failed'; };
  await view.action('[data-codex-sign-in]', { codexSignIn:'codex@2' });
  assert.equal(view.errors.at(-1), 'Não foi possível entrar no Codex. Tente novamente.');
  assert.doesNotMatch(view.on, /codex-progress|data-codex-cancel/);
  assert.equal(view.watch, undefined);
});

test('Reopened Settings can follow a pending creation and offer retry on failure or timeout', async () => {
  const view = await settings([]);
  view.api.get_codex_auth = () => ({ status:'waiting', profile_id:'codex@work', opened:true });
  await view.page.watchCodexLogin();
  assert.match(view.on, /data-codex-cancel>Cancelar.*Codex \(work\) · Continue no navegador e entre com a conta deste perfil\./);
  view.api.get_codex_auth = () => ({ status:'timedOut', profile_id:'codex@work' });
  await view.watch();
  assert.match(view.on, /expirou.*data-codex-sign-in="codex@work">Tentar novamente/);
  view.api.connect_codex_account = () => { throw 'failed'; };
  view.api.get_codex_auth = () => ({ status:'failed', profile_id:'codex@work' });
  await view.action('[data-codex-sign-in]', { codexSignIn:'codex@work' });
  assert.match(view.on, /Não foi possível entrar no Codex.*Tentar novamente/);
  assert.equal(view.watch, undefined);
  assert.equal(view.calls.some(c => c.command === 'add_codex_account' || c.command.startsWith('set_')), false);
});

test('Codex row and login keys have translations for every Settings language', async () => {
  const view = await settings([]);
  assert.equal(vm.runInContext('Object.values(STATIC_TEXT).every(table => CODEX_ROW_KEYS.every(k => table[k]))', view.page), true);
});
