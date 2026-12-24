import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const html = readFileSync(new URL('../web.html', import.meta.url), 'utf8');
const start = html.indexOf('function historyMessageKey');
const helperEnd = html.indexOf('function renderHistoryView');
const flowEnd = html.indexOf('function closeHistory');
assert.ok(start >= 0 && helperEnd > start && flowEnd > helperEnd, 'history helper and flow blocks must exist');
const { mergeLatestHistory, sameUserText, filterSessions, readOnlySession, sameHistoryTarget } = new Function(
  `${html.slice(start, helperEnd)}; return { mergeLatestHistory, sameUserText, filterSessions, readOnlySession, sameHistoryTarget };`,
)();
const message = (role, text) => ({ role, text });

function createHistoryHarness(apiImpl) {
  const elements = new Map();
  const makeEl = () => ({
    textContent: '',
    innerHTML: '',
    value: '',
    scrollTop: 0,
    scrollHeight: 100,
    clientHeight: 100,
    style: {},
    classList: {
      set: new Set(),
      add(name) { this.set.add(name); },
      remove(name) { this.set.delete(name); },
    },
  });
  const $ = id => {
    if (!elements.has(id)) elements.set(id, makeEl());
    return elements.get(id);
  };
  const wrap = makeEl();
  const document = { querySelector: () => wrap };
  const history = { state: null, pushState(state) { this.state = state; } };
  const requestAnimationFrame = fn => fn();
  const esc = s => String(s ?? '');
  const renderMarkdown = s => String(s ?? '');
  const harness = new Function(
    '$', 'document', 'history', 'requestAnimationFrame', 'esc', 'renderMarkdown', 'api',
    `let historyState = { open: false, epoch: 0, task: null, messages: [], nextBefore: 0, hasMore: false, loading: false, sending: false, pending: [] };
     ${html.slice(start, flowEnd)}
     return { openHistory, fetchHistoryPage, getState: () => historyState };`,
  )($, document, history, requestAnimationFrame, esc, renderMarkdown, apiImpl);
  return { ...harness, elements };
}

test('initial history load keeps server order', () => {
  const incoming = [message('user', '旧问题'), message('assistant', '旧回答')];
  const merged = mergeLatestHistory([], incoming, []);
  assert.deepEqual(merged.messages, incoming);
  assert.equal(merged.added, 2);
});

test('latest refresh appends only new messages and preserves loaded older pages', () => {
  const existing = [message('user', '更早'), message('user', '1'), message('assistant', '回答 1')];
  const incoming = [message('user', '1'), message('assistant', '回答 1'), message('assistant', '新回复')];
  const merged = mergeLatestHistory(existing, incoming, []);
  assert.deepEqual(merged.messages.map(m => m.text), ['更早', '1', '回答 1', '新回复']);
  assert.equal(merged.added, 1);
});

test('a full page of new messages does not require an overlap', () => {
  const existing = [message('user', '旧')];
  const incoming = [message('user', '新 1'), message('assistant', '新 2')];
  const merged = mergeLatestHistory(existing, incoming, []);
  assert.deepEqual(merged.messages.map(m => m.text), ['旧', '新 1', '新 2']);
  assert.equal(merged.added, 2);
});

test('pending sent message remains visible until that new message reaches history', () => {
  const old = [message('user', '1')];
  const pending = [message('user', '1')];
  const notYetStored = mergeLatestHistory(old, old, pending);
  assert.equal(notYetStored.pending.length, 1, 'an older identical message must not clear the new pending message');

  const stored = mergeLatestHistory(old, [old[0], old[0]], pending);
  assert.equal(stored.added, 1);
  assert.equal(stored.pending.length, 0);
  assert.equal(stored.messages.length, 2);
});

test('user text matching follows whitespace cleanup and 300 character preview limit', () => {
  assert.equal(sameUserText(' 1\n', '1'), true);
  const long = '中'.repeat(301);
  assert.equal(sameUserText(long, long.slice(0, 300)), true);
  assert.equal(sameUserText('另一条', '1'), false);
});

test('openHistory fetches initial page, blocks concurrent re-entry, and releases loading', async () => {
  const requests = [];
  let resolveFirst;
  let callCount = 0;
  const harness = createHistoryHarness(url => {
    requests.push(url);
    callCount++;
    if (callCount === 1) {
      return new Promise(resolve => { resolveFirst = resolve; });
    }
    return Promise.resolve({
      messages: [message('user', '第一条'), message('assistant', '第二条')],
      hasMore: false,
      nextBefore: 2,
    });
  });

  const task = {
    id: 'iterm:1',
    tabLabel: 'Tab 1',
    channel: 'Codex',
    agentKind: 'codex',
    sessionId: 'sid-1',
    terminalApp: 'iTerm2',
    terminalTargetId: 'target-1',
  };

  const opening = harness.openHistory(task);
  assert.equal(requests.length, 1, 'openHistory must immediately issue the first /api/history request');
  assert.equal(harness.getState().loading, true);
  assert.equal(harness.elements.get('historyTopTip').textContent, '正在加载历史会话…');

  // 并发重入必须被拦截
  await harness.fetchHistoryPage(true, true);
  assert.equal(requests.length, 1, 'concurrent fetchHistoryPage must be ignored while loading');

  resolveFirst({
    messages: [message('user', '第一条')],
    hasMore: true,
    nextBefore: 1,
  });
  await opening;

  assert.equal(harness.getState().loading, false);
  assert.equal(harness.getState().messages.length, 1);
  assert.match(harness.elements.get('historyList').innerHTML, /第一条/);

  // 首次请求完成后，手动或定时刷新应正常发起
  await harness.fetchHistoryPage(true, true);
  assert.equal(requests.length, 2);
  assert.equal(harness.getState().messages.length, 2);
  assert.match(harness.elements.get('historyList').innerHTML, /第二条/);
});

test('fetchHistoryPage releases loading on failure so retry succeeds', async () => {
  let attempt = 0;
  const harness = createHistoryHarness(() => {
    attempt++;
    if (attempt === 1) return Promise.reject(new Error('network error'));
    return Promise.resolve({
      messages: [message('user', '重试成功')],
      hasMore: false,
      nextBefore: 1,
    });
  });

  const task = { id: 'iterm:2', tabLabel: 'Tab 2', agentKind: 'codex', sessionId: 'sid-2' };
  await harness.openHistory(task);
  assert.equal(attempt, 1);
  assert.equal(harness.getState().loading, false, 'loading must reset after request failure');
  assert.equal(harness.elements.get('historyTopTip').textContent, '加载失败，请点击右上角刷新重试');

  await harness.fetchHistoryPage(true);
  assert.equal(attempt, 2);
  assert.equal(harness.getState().messages.length, 1);
  assert.match(harness.elements.get('historyList').innerHTML, /重试成功/);
});

test('catalog filter supports client, project, title, id and time together', () => {
  const rows = [
    {kind:'codex',project:'~/One',sid:'first',title:'原会话',updated:1000},
    {kind:'pi',project:'~/Two',sid:'second',title:'新会话',updated:86401000}
  ];
  assert.deepEqual(filterSessions(rows, 'codex', 'ONE', 0, 0), [rows[0]]);
  assert.deepEqual(filterSessions(rows, '', '会话', 1, 86402000), [rows[1]]);
  assert.deepEqual(filterSessions(rows, '', 'first', 0, 0), [rows[0]]);
  assert.deepEqual(filterSessions(rows, 'pi', 'one', 0, 0), []);
});

test('closed history has no send target, even when the same tab is reused', async () => {
  const requests = [];
  const harness = createHistoryHarness(async url => {
    requests.push(url);
    return {messages:[message('user','archived')], nextBefore:1, hasMore:false};
  });
  const item = readOnlySession({kind:'codex', sid:'original', title:'历史', terminalTargetId:'wrong'});
  await harness.openHistory(item);
  const params = new URL(requests[0], 'http://localhost').searchParams;
  assert.equal(params.get('sid'), 'original');
  assert.equal(params.has('taskID'),false);
  assert.equal(harness.elements.get('historyFoot').style.display,'none');
  assert.equal(harness.elements.get('historyReadonly').hidden,false);
  assert.equal(sameHistoryTarget(item, item),false);
  const live={...item,id:'tab',terminalTargetId:'term'};
  assert.equal(sameHistoryTarget(live,{...live}),true);
  for (const key of ['id','sessionId','agentKind','terminalTargetId']) {
    assert.equal(sameHistoryTarget(live,{...live,[key]:'changed'}),false);
  }
});
