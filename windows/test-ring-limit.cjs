// Run with node --test test-ring-limit.cjs from windows/.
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
const HOUR = 3600000, WEEK = 168 * HOUR;
const win = (id, used, duration_ms, left = HOUR) => ({ id, label: id, used, duration_ms, resets_at: Date.now() + left });

// The production renderer against a small DOM. `tone` stands in for the colour, so an arc says what it drew
function draw(base, windows, { limit, weeklyRing = 'outside', status = 'ok' } = {}) {
  const parts = {};
  const cell = { setAttribute() {}, querySelector: key => parts[key] ??= { classList: { toggle() {} }, setAttribute() {} } };
  const ctx = vm.createContext({
    pill: { dataset: {}, querySelector: () => cell }, reportHot() {}, fitNotch() {}, showActivity: true, workState: () => 'idle', refreshing: {}, glyphs: {},
    providers: () => [{ id: base, base, name: base, glyph: 'x', snap: { status, windows, fetched_at: Date.now(), note: '' } }],
    HOLE: '', TRACK: 'track', INK: '', WATCH: '', weeklyRing, weeklyRingDashed: false, showRemaining: false,
    agPrefs: { limit: 'automatic', model: 'gemini' }, textCopy: s => s, resetCopy: () => '', glyphHtml: () => '',
    tone: used => `used-${Math.round(used * 100)}`,
  });
  vm.runInContext([
    section('function smallPct(', 'function usedCopy('),
    section('function tightestOf(', '// CLAUDE_QUOTA_FRESHNESS_END'),
    section('function svgArc(', '// QUOTA_RING_RENDER_END'),
    limit ? `headlineLimit='${limit}';` : '',
    'renderRing();',
  ].join('\n'), ctx);
  const arc = key => (parts[key].innerHTML.match(/used-(\d+)/) || [])[1] ?? null;
  return { figure: parts['.pct'].textContent, main: arc('svg.reading'), thin: arc('svg.ring') };
}
const claude = () => [win('session', .4, 5 * HOUR), win('weekly_all', .2, WEEK), win('weekly_scoped', .06, WEEK)];
const weeksOnly = () => claude().slice(1);

test('A Claude plan with only weekly limits shows the week instead of a dash', () => {
  for (const limit of [undefined, '5h', 'weekly'])
    for (const weeklyRing of ['off', 'inside', 'outside'])
      assert.deepEqual(draw('claude', weeksOnly(), { limit, weeklyRing }), { figure: '20%', main: '20', thin: null });
});

test('The short limit leads by default and the week leads on request', () => {
  assert.deepEqual(draw('claude', claude()), { figure: '40%', main: '40', thin: '20' });
  assert.deepEqual(draw('claude', claude(), { limit: 'weekly' }), { figure: '20%', main: '20', thin: '40' });
  assert.deepEqual(draw('claude', claude(), { limit: 'weekly', weeklyRing: 'off' }), { figure: '20%', main: '20', thin: null });
  const codex = [win('primary', .49, 5 * HOUR), win('secondary', .28, WEEK)];
  assert.deepEqual(draw('codex', codex), { figure: '49%', main: '49', thin: '28' });
  assert.deepEqual(draw('codex', codex, { limit: 'weekly' }), { figure: '28%', main: '28', thin: '49' });
});

test('Only a week longer than the declared window takes the lead', () => {
  const reversed = [win('primary', .3, WEEK), win('secondary', .6, 5 * HOUR)];
  assert.equal(draw('codex', reversed, { limit: 'weekly' }).figure, '30%');
  const commandcode = [win('monthly', .1), win('weekly', .5)];
  assert.equal(draw('commandcode', commandcode, { limit: 'weekly' }).figure, '10%');
  assert.equal(draw('claude', claude().slice(0, 1), { limit: 'weekly' }).figure, '40%');
  // Antigravity has a "Notch reads" choice of its own
  const lanes = [win('gemini-5h', .7, 5 * HOUR), win('gemini-weekly', .1, WEEK)];
  assert.deepEqual(draw('gemini', lanes, { limit: 'weekly' }), draw('gemini', lanes));
});

test('A session past its reset or an account signed out still reads as a dash', () => {
  const expired = claude();
  expired[0].resets_at = Date.now() - 1;
  assert.equal(draw('claude', expired).figure, '—');
  assert.equal(draw('claude', expired, { limit: 'weekly' }).figure, '20%');
  assert.deepEqual(draw('claude', weeksOnly(), { status: 'needsAuth' }), { figure: '—', main: null, thin: null });
  // Another provider's missing window is still never replaced by its week
  assert.equal(draw('codex', [win('secondary', .28, WEEK)]).figure, '—');
});
