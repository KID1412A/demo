import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const html = readFileSync(new URL('../web.html', import.meta.url), 'utf8');
const start = html.indexOf('const MODEL_KINDS');
const end = html.indexOf('function openModelSheet');
assert.ok(start >= 0 && end > start, 'model helper block must exist');
const { canSwitchModel, modelRequestBody, modelOptionLabel, modelReasoningLevels, isCurrentModel } = new Function(
  `${html.slice(start, end)}; return { canSwitchModel, modelRequestBody, modelOptionLabel, modelReasoningLevels, isCurrentModel };`,
)();

const task = (overrides = {}) => ({
  id: 'iterm-1', agentKind: 'pi', terminalApp: 'iTerm2', terminalTargetId: 'term-1',
  sessionId: 'session-1', modelName: 'catpaw/glm-5.4', ...overrides,
});

test('only bound iTerm2 sessions of pi, claude and codex can switch model', () => {
  for (const kind of ['pi', 'claude', 'codex', 'Claude']) {
    assert.equal(canSwitchModel(task({ agentKind: kind })), true, kind);
  }
  assert.equal(canSwitchModel(task({ agentKind: 'opencode' })), false);
  assert.equal(canSwitchModel(task({ agentKind: '' })), false);
  assert.equal(canSwitchModel(task({ terminalApp: 'Ghostty' })), false);
  assert.equal(canSwitchModel(task({ terminalTargetId: '' })), false);
  assert.equal(canSwitchModel(null), false);
});

test('model request carries the verified task identity, selected model and optional reasoning', () => {
  assert.deepEqual(modelRequestBody(task(), 'catpaw/glm-5.4'), {
    taskID: 'iterm-1', targetId: 'term-1', model: 'catpaw/glm-5.4',
  });
  assert.deepEqual(modelRequestBody(task(), 'catpaw/glm-5.4', 'high'), {
    taskID: 'iterm-1', targetId: 'term-1', model: 'catpaw/glm-5.4', reasoning: 'high',
  });
  assert.deepEqual(modelRequestBody(task(), 'catpaw/glm-5.4', '  '), {
    taskID: 'iterm-1', targetId: 'term-1', model: 'catpaw/glm-5.4',
  });
  assert.deepEqual(modelRequestBody(undefined, 'x'), { taskID: '', targetId: '', model: 'x' });
  assert.deepEqual(modelRequestBody(task(), undefined), { taskID: 'iterm-1', targetId: 'term-1', model: '' });
  assert.deepEqual(modelReasoningLevels({ id: 'catpaw/glm-5.4', reasoningLevels: ['low', 'medium', 'high'] }), ['low', 'medium', 'high']);
  assert.deepEqual(modelReasoningLevels({ id: 'friday/kimi-k3' }), []);
});

test('option label shows the name and id only when they differ', () => {
  assert.equal(modelOptionLabel({ id: 'friday/kimi-k3.1-pro', label: '[Friday] kimi-k3.1-pro' }),
    '[Friday] kimi-k3.1-pro（friday/kimi-k3.1-pro）');
  assert.equal(modelOptionLabel({ id: 'deepseek-v4.1-flash[1M]', label: 'deepseek-v4.1-flash[1M]' }),
    'deepseek-v4.1-flash[1M]');
  assert.equal(modelOptionLabel({ id: 'gpt-6.3-astra' }), 'gpt-6.3-astra');
});

test('current model matches an exact id or a provider-prefixed id', () => {
  assert.equal(isCurrentModel(task({ modelName: 'glm-5.4' }), { id: 'catpaw/glm-5.4' }), true);
  assert.equal(isCurrentModel(task({ modelName: 'catpaw/glm-5.4' }), { id: 'catpaw/glm-5.4' }), true);
  assert.equal(isCurrentModel(task({ modelName: 'glm-5.4' }), { id: 'catpaw/glm-5.3' }), false);
  assert.equal(isCurrentModel(task({ modelName: '' }), { id: 'catpaw/glm-5.4' }), false);
  assert.equal(isCurrentModel(task({ modelName: '' }), null), false);
});

test('card exposes a model switch button and the sheet talks to /api/models and /api/model', () => {
  assert.match(html, /data-model-open=/);
  assert.match(html, /id="modelBackdrop"/);
  assert.match(html, /id="modelBackBtn"/);
  assert.match(html, /data-reasoning-pick=/);
  assert.match(html, /\/api\/models\?kind=/);
  assert.match(html, /\/api\/model'/);
  assert.match(html, /MODEL_KINDS = \['pi', 'claude', 'codex'\]/);
});
