import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const html = readFileSync(new URL('../web.html', import.meta.url), 'utf8');

test('pairing code is exchanged for the token and stripped from the URL', () => {
  assert.match(html, /urlParams\.get\('pair'\)/);
  assert.match(html, /\/api\/pair/);
  assert.match(html, /history\.replaceState/);
  assert.doesNotMatch(html, /urlParams\.get\('token'\)/);
});

test('token is sent as an Authorization header, never a URL parameter', () => {
  assert.match(html, /'Authorization': 'Bearer ' \+ token/);
  assert.doesNotMatch(html, /[?&]token=/);
});

test('Android WebView hands the token to the page without a URL', () => {
  assert.match(html, /AndroidDashboard\.getToken/);
});

test('web auto-reloads on webVersion change only when connected and idle', () => {
  const start = html.indexOf('function canAutoReloadOnUpdate');
  const end = html.indexOf('async function fetchSnapshot');
  assert.ok(start >= 0 && end > start, 'canAutoReloadOnUpdate helper must exist');
  const { canAutoReloadOnUpdate } = new Function(`${html.slice(start, end)}; return { canAutoReloadOnUpdate };`)();
  const base = {
    loadedWebVersion: 'v1', nextWebVersion: 'v2', nativeStale: false, allowReloadOnUpdate: false,
    typing: false, historyOpen: false, replyOpen: false, hasDrafts: false,
    busy: false, pinSheetOpen: false, sleepPanelOpen: false, sessionsOpen: false, hasPendingApprovals: false,
  };
  assert.equal(canAutoReloadOnUpdate(base), true);
  assert.equal(canAutoReloadOnUpdate({ ...base, nextWebVersion: 'v1' }), false);
  assert.equal(canAutoReloadOnUpdate({ ...base, nativeStale: true }), false);
  assert.equal(canAutoReloadOnUpdate({ ...base, nativeStale: true, allowReloadOnUpdate: true }), false);
  for (const key of ['typing', 'historyOpen', 'replyOpen', 'hasDrafts', 'busy', 'pinSheetOpen', 'modelSheetOpen', 'sleepPanelOpen', 'sessionsOpen', 'hasPendingApprovals']) {
    assert.equal(canAutoReloadOnUpdate({ ...base, [key]: true }), false, `must not auto-reload while ${key}`);
    assert.equal(canAutoReloadOnUpdate({ ...base, [key]: true, allowReloadOnUpdate: true }), true, `manual reload allowed while ${key}`);
  }
});
