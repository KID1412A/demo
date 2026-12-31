import { mkdirSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
import { homedir } from 'node:os';
import { join } from 'node:path';
import type { ExtensionAPI, ExtensionContext } from '@earendil-works/pi-coding-agent';
import type { Terminal } from '@earendil-works/pi-tui';
import { outcomes } from './outcomes.ts';
import { redactSecrets, requestedModel } from './reporting.ts';

const dir = join(homedir(), 'Library/Caches/com.local.AgentTaskObserver');
const file = join(dir, `pi-${process.pid}.json`);
const short = (s = '') => Array.from(redactSecrets(s).slice(0, 480).replace(/[\s\x00-\x1f\x7f]+/g, ' ').trim()).slice(0, 120).join('');

export function observer(pi: ExtensionAPI) {
  const correctStatus = outcomes(pi);
  let last = '', summary = '', issue = '', state = 'idle';
  let active: ExtensionContext | undefined;
  let epoch = '';
  let registered = '';
  function publish(ctx: ExtensionContext, renew = false) {
    if (!active || ctx.mode !== 'tui') return;
    const sessionID = ctx.sessionManager.getSessionId();
    if (sessionID !== active.sessionManager.getSessionId()) return;
    if (registered !== sessionID) {
      epoch = randomUUID();
      registered = sessionID;
    }
    const data = JSON.stringify({
      sessionID, state, cwd: ctx.cwd, version: 2, epoch,
      terminalID: process.env.ITERM_SESSION_ID?.split(':').pop() || undefined,
      title: short(ctx.sessionManager.getSessionName()), summary: issue ? short(issue + ' · ' + summary) : summary,
      provider: ctx.model?.provider, model: ctx.model && requestedModel(ctx.model),
      effort: ctx.model?.reasoning ? ctx.thinkingLevel : '',
    });
    if (!renew && data === last) return;
    const tmp = `${file}.${Date.now()}.tmp`;
    try {
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      writeFileSync(tmp, data, { flag: 'wx', mode: 0o600 });
      renameSync(tmp, file);
      last = data;
    } catch {
      // The optional observer must not interrupt the editor if its cache is unavailable.
      try { rmSync(tmp, { force: true }); } catch {}
    }
  }
  function refresh(ctx: ExtensionContext) {
    if (ctx.mode !== 'tui') return;
    summary = '';
    for (const entry of [...ctx.sessionManager.getBranch()].reverse()) {
      if (entry.type !== 'message' || !['user', 'assistant'].includes(entry.message.role)) continue;
      const content = entry.message.content;
      const text = typeof content === 'string' ? content :
        content.filter(p => p.type === 'text').map(p => p.text).join('\n');
      summary = short(text);
      if (summary) break;
    }
    publish(ctx);
  }
  pi.on('session_tree', (_, ctx) => refresh(ctx));
  pi.on('session_info_changed', (_, ctx) => publish(ctx));
  pi.on('model_select', (_, ctx) => publish(ctx));
  pi.on('thinking_level_select', (_, ctx) => publish(ctx));
  pi.on('message_end', (_event, ctx) => refresh(ctx));
  return (terminal: Terminal, ctx: ExtensionContext) => {
    active = ctx;
    epoch = randomUUID();
    registered = ctx.sessionManager.getSessionId();
    const original = terminal.setProgramStatus;
    terminal.setProgramStatus = raw => {
      if (active !== ctx) return;
      const status = correctStatus(raw);
      // Only locally generated labels belong in the panel, never a provider error body.
      issue = status !== raw ? status.message ?? '' : '';
      original.call(terminal, status);
      state = status.state === 'working' ? 'running' : status.state === 'blocked' ? 'waiting' :
        status.state === 'clear' ? 'idle' : status.state;
      publish(ctx);
    };
    refresh(ctx);
    const heartbeat = setInterval(() => { if (active === ctx) publish(ctx, true); }, 15000);
    heartbeat.unref();
    return (options?: { keepStateFile?: boolean }) => {
      clearInterval(heartbeat);
      if (active !== ctx) return;
      active = undefined;
      terminal.setProgramStatus = original;
      // A reload keeps the state file so the panel never loses the session id
      // while the replacement instance is starting up.
      if (!options?.keepStateFile) {
        try { rmSync(file, { force: true }); } catch {}
      }
      last = '';
      issue = '';
      state = 'idle';
    };
  };
}
