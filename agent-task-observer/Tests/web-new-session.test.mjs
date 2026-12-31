import assert from 'node:assert/strict';
import test from 'node:test';
import { readFileSync } from 'node:fs';
import { webcrypto } from 'node:crypto';

const html = readFileSync(new URL('../web.html', import.meta.url), 'utf8');
const block = html.slice(html.indexOf('function launchedTask'), html.indexOf('let sessionIndex ='));
function setup(api) {
  const controls = {};
  const $ = id => controls[id] ??= {
    classList: { toggle() {} }, value: '', focus() {}, close() { this.open = false; }
  };
  $('newSession').open = true;
  $('newKind').value = 'pi';
  $('newCwd').value = '~/项目';
  $('newPrompt').value = '你好';
  const opened = [];
  let timeout;
  const check = new Function('$','api','openHistory','fetchSnapshot','crypto','setTimeout','clearTimeout',
    block + "; newStage('edit'); return checkNewSession;")(
    $, api, task => opened.push(task), () => {}, webcrypto, f => { timeout = f; }, () => {});
  return { $, opened, check, expire: () => timeout() };
}
const ready = {ok:true, targetId:'new'};
const task = {id:'t', sessionId:'s', agentKind:'pi', terminalApp:'iTerm2', terminalTargetId:'new'};

test('only explicit confirmation retries with permission to launch iTerm2', async () => {
  const calls = [];
  const { $ } = setup(async (path, opts) => {
    assert.equal(path, '/api/session/new');
    assert.equal(opts.method, 'POST');
    calls.push(JSON.parse(opts.body));
    return calls.length === 1 ? {needsConfirmation:true} : ready;
  });
  await $('newSubmit').onclick();
  assert.equal($('newCancel').textContent, '终止');
  assert.equal($('newCwd').disabled, true);
  assert.equal(calls[0].launchITerm, false);
  await $('newSubmit').onclick();
  assert.equal(calls.length, 2);
  assert.deepEqual(calls[1], {...calls[0], launchITerm:true});
  assert.equal(calls[1].cwd, '~/项目');
  assert.equal(calls[1].prompt, '你好');
});

test('stopping leaves iTerm2 closed and does not retry', async () => {
  let calls = 0;
  const { $ } = setup(async () => { calls++; return {needsConfirmation:true}; });
  await $('newSubmit').onclick();
  $('newCancel').onclick();
  assert.equal($('newSession').open, false);
  assert.equal(calls, 1);
});

test('ignore double click, stale data, wrong or ambiguous targets; open exactly once', async () => {
  let calls = 0;
  const { $, opened, check } = setup(async () => { calls++; return ready; });
  await Promise.all([$('newSubmit').onclick(), $('newSubmit').onclick()]);
  assert.equal(calls, 1);
  check({nativeStale:true,tasks:[task]});
  check({tasks:[task, task]});
  check({tasks:[{...task,terminalTargetId:'old'}, {...task,agentKind:'claude'},
    {...task,terminalApp:'Ghostty'}, {...task,sessionId:''}]});
  assert.deepEqual(opened, []);
  check({tasks:[task]});
  check({tasks:[task]});
  assert.deepEqual(opened, [task]);
});

test('OpenCode needs a prompt; invalid directory allows correction', async () => {
  let calls = 0;
  const { $ } = setup(async () => { calls++; return {error:'目录不存在'}; });
  $('newKind').value = 'opencode';
  $('newPrompt').value = ' ';
  await $('newSubmit').onclick();
  assert.equal(calls, 0);
  $('newPrompt').value = 'test';
  await $('newSubmit').onclick();
  assert.equal(calls, 1);
  assert.equal($('newCwd').disabled, false);
  assert.equal($('newStatus').textContent, '目录不存在');
});

test('timeout or lost response never retries or navigates later', async () => {
  for (const response of [ready, null, {unknown:true,error:'unknown'}]) {
    const { $, expire, check, opened } = setup(async () => {
      if (!response) throw Error('network');
      return response;
    });
    await $('newSubmit').onclick();
    if (response === ready) expire();
    assert.equal($('newSubmit').disabled, true);
    check({tasks:[task]});
    assert.deepEqual(opened, []);
  }
});
