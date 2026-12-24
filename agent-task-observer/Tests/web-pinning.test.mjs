import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const html = readFileSync(new URL('../web.html', import.meta.url), 'utf8');
const start = html.indexOf('function pinKeyForTask');
const end = html.indexOf('function renderPinSheet');
assert.ok(start >= 0 && end > start, 'pin helper block must exist');
const { pinKeyForTask, pinRequestBody, pinActionLabel } = new Function(
  `${html.slice(start, end)}; return { pinKeyForTask, pinRequestBody, pinActionLabel };`,
)();

const task = (overrides = {}) => ({
  id: 'iterm-1', agentKind: 'codex', sessionId: 'session-1', pinKey: 'codex:session-1', pinned: false,
  ...overrides,
});

test('pin key uses agent kind and stable session id, not changing tab id', () => {
  assert.equal(pinKeyForTask(task()), 'codex:session-1');
  assert.equal(pinKeyForTask(task({ pinKey: '', agentKind: 'pi', sessionId: 'session-9' })), 'pi:session-9');
  assert.equal(pinKeyForTask(task({ pinKey: '', agentKind: '', sessionId: 'session-1' })), '');
  assert.equal(pinKeyForTask(task({ pinKey: '', sessionId: '' })), '');
});

test('pin request preserves desired state and never uses tab id as session identity', () => {
  assert.deepEqual(pinRequestBody(task(), true), {
    agentKind: 'codex', sessionId: 'session-1', pinned: true,
  });
  assert.deepEqual(pinRequestBody(task({ pinned: true }), false), {
    agentKind: 'codex', sessionId: 'session-1', pinned: false,
  });
});

test('pin action toggles label between pin and unpin', () => {
  assert.equal(pinActionLabel(task()), '置顶会话');
  assert.equal(pinActionLabel(task({ pinned: true })), '取消置顶');
});

test('web card exposes long-press, right-click, and an accessible pin button', () => {
  assert.match(html, /data-pin-task=/);
  assert.match(html, /pointerdown/);
  assert.match(html, /contextmenu/);
  assert.match(html, /aria-label="\$\{t\.pinned \? '取消置顶' : '置顶会话'\}"/);
  assert.match(html, /\/api\/pin/);
  assert.match(html, /pinConfirmBtn/);
});

test('web renders pinned section header and divider between pinned and unpinned cards', () => {
  assert.match(html, /class="pin-section-head"/);
  assert.match(html, /class="pin-divider"/);
  assert.match(html, /已置顶/);
  assert.match(html, /其他会话/);
});

test('web floats pending approvals above pinned sessions with a sticky jump bar', () => {
  assert.match(html, /id="approvalStickyBar"/);
  assert.match(html, /id="approvalJumpBtn"/);
  assert.match(html, /class="approval-section-head"/);
  assert.match(html, /待审批/);
});

