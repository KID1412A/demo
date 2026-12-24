import assert from 'node:assert/strict';
import test from 'node:test';
import { join } from 'node:path';
import { homedir } from 'node:os';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { readFileSync } from 'node:fs';

const loaderUrl = pathToFileURL(
  '/opt/homebrew/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/extensions/loader.js',
).href;
const { loadExtensions } = await import(loaderUrl);
const extensionPath = fileURLToPath(new URL('../prompt.ts', import.meta.url));

function createFakeTui() {
  let showHardwareCursor = false;
  return {
    terminal: {
      write() {},
      setTitle() {},
      setProgress() {},
      setProgramStatus() {},
      isKittyProtocolActive: () => false,
    },
    getShowHardwareCursor: () => showHardwareCursor,
    setShowHardwareCursor(next: boolean) {
      showHardwareCursor = next;
    },
    requestRender() {},
  };
}

function createFakeKeys() {
  return {
    matches: (_data: string, _action: string) => false,
    getKeys: () => [],
  };
}

test('PromptEditor backfills user prompt history from current session branch on session_start', async () => {
  const loaded = await loadExtensions([extensionPath], process.cwd());
  assert.deepEqual(loaded.errors, []);
  const ext = loaded.extensions[0];

  let factory: ((tui: any, theme: any, keys: any) => any) | undefined;
  const branchEntries = [
    { type: 'message', id: '1', parentId: null, timestamp: '', message: { role: 'user', content: '第一条提问' } },
    { type: 'message', id: '2', parentId: '1', timestamp: '', message: { role: 'assistant', content: [{ type: 'text', text: '回答' }] } },
    { type: 'compaction', id: '3', parentId: '2', timestamp: '', summary: '摘要', firstKeptEntryId: '4', tokensBefore: 100 },
    {
      type: 'message',
      id: '4',
      parentId: '3',
      timestamp: '',
      message: {
        role: 'user',
        content: [
          { type: 'text', text: '第二条' },
          { type: 'image', data: 'x', mimeType: 'image/png' },
          { type: 'text', text: '提问' },
        ],
      },
    },
    { type: 'message', id: '5', parentId: '4', timestamp: '', message: { role: 'user', content: '   ' } },
    { type: 'custom', id: '6', parentId: '5', timestamp: '', customType: 'pi-display-notice', data: ['忽略'] },
    { type: 'message', id: '7', parentId: '6', timestamp: '', message: { role: 'user', content: '第三条提问' } },
  ];

  const ctx: any = {
    mode: 'tui',
    cwd: process.cwd(),
    sessionManager: {
      getBranch: () => [...branchEntries],
      getSessionId: () => 'test-session',
      getSessionName: () => 'test',
    },
    ui: {
      setEditorComponent(fn: any) {
        factory = fn;
      },
    },
  };

  for (const fn of ext.handlers.get('session_start') ?? []) {
    await fn({ type: 'session_start', reason: 'reload' }, ctx);
  }
  assert.ok(factory, 'session_start should register custom editor factory');

  try {
    const editor = factory!(createFakeTui(), { borderColor: (s: string) => s, selectList: {} }, createFakeKeys());
    assert.deepEqual(editor.history, ['第三条提问', '第二条提问', '第一条提问']);
    const state = JSON.parse(readFileSync(join(homedir(), 'Library/Caches/com.local.AgentTaskObserver', 'pi-' + process.pid + '.json'), 'utf8'));
    assert.equal(state.sessionID, 'test-session');
    assert.equal(state.version, 2);
    assert.ok(state.epoch);
    assert.equal(state.terminalID, process.env.ITERM_SESSION_ID?.split(':').pop() || undefined);
  } finally {
    for (const fn of ext.handlers.get('session_shutdown') ?? []) {
      await fn({ type: 'session_shutdown', reason: 'reload' }, ctx);
    }
  }
});

test('non-tui mode does not register custom editor component', async () => {
  const loaded = await loadExtensions([extensionPath], process.cwd());
  assert.deepEqual(loaded.errors, []);
  const ext = loaded.extensions[0];

  let called = false;
  const ctx: any = {
    mode: 'print',
    cwd: process.cwd(),
    sessionManager: { getBranch: () => [] },
    ui: {
      setEditorComponent() {
        called = true;
      },
    },
  };

  for (const fn of ext.handlers.get('session_start') ?? []) {
    await fn({ type: 'session_start', reason: 'startup' }, ctx);
  }
  assert.equal(called, false);
});
