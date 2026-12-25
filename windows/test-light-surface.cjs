// Run with node --test test-light-surface.cjs from windows/.
// Keeps all Windows pages on the same appearance contract: a light choice has a complete palette,
// SVG colours follow it, and windows that are only briefly visible get it before their first frame.
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const assert = require('node:assert/strict');
const { test } = require('node:test');
const vm = require('node:vm');

const root = __dirname;
const css = readFileSync(join(root, 'codenotch/ui/notch-theme.css'), 'utf8');
const notch = readFileSync(join(root, 'codenotch/ui/notch.html'), 'utf8');
const settings = readFileSync(join(root, 'codenotch/ui/settings.html'), 'utf8');
const main = readFileSync(join(root, 'codenotch/src/main.rs'), 'utf8');
const settingsWindow = readFileSync(join(root, 'codenotch/src/settings_window.rs'), 'utf8');
const carry = readFileSync(join(root, 'codenotch/ui/carry.html'), 'utf8');
const carryWindow = readFileSync(join(root, 'codenotch/src/carry.rs'), 'utf8');

function cssBlock(source, selector) {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const match = source.match(new RegExp(`${escaped}\\s*\\{([\\s\\S]*?)\\}`));
  assert.ok(match, `missing ${selector} palette`);
  return match[1];
}

function palette(source, selector) {
  const tokens = new Map();
  for (const [, name, value] of cssBlock(source, selector).matchAll(/(--[\w-]+)\s*:\s*([^;]+);/g)) {
    tokens.set(name, value.trim());
  }
  assert.ok(tokens.size > 0, `${selector} declares tokens`);
  return tokens;
}

test('light surface is a complete palette and redraws the inline SVG colours', () => {
  const dark = palette(css, ':root');
  const light = palette(css, ':root[data-theme="light"]');

  assert.deepEqual([...light.keys()].sort(), [...dark.keys()].sort(),
    'a token absent from light silently keeps its dark value');
  assert.deepEqual(Object.fromEntries([
    ['--pill', '#f5f5f7'],
    ['--card', '#ffffff'],
    ['--ink', '#1d1d1f'],
    ['--ink-dim', '#6b6b6b'],
    ['--ample', '#00A356'],
    ['--watch', '#B08800'],
    ['--crit', '#FF3F00'],
  ].map(([name, value]) => [name, light.get(name)])), {
    '--pill': '#f5f5f7',
    '--card': '#ffffff',
    '--ink': '#1d1d1f',
    '--ink-dim': '#6b6b6b',
    '--ample': '#00A356',
    '--watch': '#B08800',
    '--crit': '#FF3F00',
  });
  assert.notEqual(light.get('--pill'), dark.get('--pill'), 'the selected light palette is distinct');

  assert.match(notch, /function readPalette\(\)\s*\{[\s\S]*?getComputedStyle\(document\.documentElement\)[\s\S]*?--track[\s\S]*?--ample/,
    'inline SVG values are read from the active palette');
  const applyTheme = notch.match(/function applyTheme\(name\)\s*\{([\s\S]*?)\n\}/);
  assert.ok(applyTheme, 'the notch applies a resolved theme');
  for (const page of [notch, settings]) {
    const source = page.match(/function applyTheme\(name\)\s*\{[\s\S]*?\n\}/)[0];
    const dataset = {};
    const update = vm.runInNewContext('(' + source + ')', {
      document: {documentElement: {dataset}}, card: null,
      readPalette() {}, renderRing() {}, applyAccent() {},
    });
    for (const name of ['light','dark','transparent','glass','unknown']) {
      update(name);
      assert.equal(dataset.theme, name === 'unknown' ? 'dark' : name);
    }
  }
  assert.match(applyTheme[1], /readPalette\(\);\s*renderRing\(\);/,
    'changing theme redraws the ring with the new inline colours');
  assert.match(applyTheme[1], /if\(card&&card\.classList\.contains\('show'\)\) renderCard\(\);/,
    'an open card redraws its dots too');
  assert.match(notch, /invoke\('get_theme_resolved'\)\.then\(applyTheme\)/);
  assert.match(notch, /listen\('theme_resolved',e=>applyTheme\(e\.payload\)\)/);
});

test('Settings and the carry overlay receive the same theme before either can paint', () => {
  const themeRow = settings.match(/<span class="seg" id="seg-theme">([\s\S]*?)<\/span>/);
  assert.ok(themeRow, 'Settings exposes a theme row');
  for (const choice of ['system', 'light', 'dark', 'transparent', 'glass']) {
    assert.match(themeRow[1], new RegExp(`data-v="${choice}"`));
  }
  assert.match(settings, /:root\[data-theme="light"\]/, 'Settings has a light palette');
  assert.match(settings, /invoke\('set_theme', \{ theme: want \}\)/, 'Settings persists a choice');
  assert.match(settings, /call\('get_theme_resolved', undefined, null\)\.then\(v => \{ if\(typeof v === 'string'\) applyTheme\(v\); \}\)/,
    'Settings asks for the resolved value when it opens');

  const initialization = /\.initialization_script\(crate::theme_script\(crate::resolved_theme\(app\)\)\)/;
  assert.match(settingsWindow, initialization, 'Settings receives its theme before the first frame');
  assert.match(carryWindow, initialization, 'the carry overlay receives its theme before the first frame');
  assert.match(main, /d\.dataset\.theme=window\.__CN_THEME__/, 'the initialization script writes data-theme');
  assert.match(main, /app\.emit\("theme_resolved", resolved_theme\(app\)\)/,
    'live choices notify every open page');
});

test('the carried notch is drawn in the notch\'s own colours', () => {
  // The notch's page is empty while carry.html draws it, so a colour of its own would show as the
  // notch changing colour when it is picked up and put down
  for (const page of [notch, carry]) {
    assert.match(page, /<link rel="stylesheet" href="notch-theme.css">/);
    assert.doesNotMatch(page, /:root\s*\{[^}]*(?:--pill|--track|--ink):/);
  }
  for (const name of ['transparent', 'glass']) {
    const material = palette(css, ':root[data-theme="'+name+'"]');
    assert.match(material.get('--pill'), /^rgba\(.+,\.\d+\)$/);
    assert.notEqual(material.get('--card'), material.get('--pill'));
  }
  assert.notEqual(palette(css, ':root[data-theme="glass"]').get('--pill'),
                  palette(css, ':root[data-theme="transparent"]').get('--pill'));
});
