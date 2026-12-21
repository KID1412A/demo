'use strict';

const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { BUILTIN_VENUES } = require('../js/venues.js');
const Calc = require('../js/calculator.js');
const { createDatabase } = require('./db.js');
const { buildFallbackMessage, fetchAndParseVenue } = require('./fetcher.js');

const ROOT_DIR = path.resolve(__dirname, '..');
const DEFAULT_HOST = '127.0.0.1';
const DEFAULT_PORT = 8787;
const DEFAULT_RATE_LIMIT_MS = 60_000;
const MAX_BODY_BYTES = 256 * 1024;

const MIME_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.ico': 'image/x-icon'
};

function sendJson(res, statusCode, payload, extraHeaders) {
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, Object.assign({
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store'
  }, extraHeaders || {}));
  res.end(body);
}

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > MAX_BODY_BYTES) {
        reject(Object.assign(new Error('请求体过大'), { statusCode: 413 }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (chunks.length === 0) {
        resolve({});
        return;
      }
      try {
        const raw = Buffer.concat(chunks).toString('utf8');
        resolve(JSON.parse(raw));
      } catch (_e) {
        reject(Object.assign(new Error('请求体不是有效的 JSON'), { statusCode: 400 }));
      }
    });
    req.on('error', reject);
  });
}

function serveStaticFile(reqPath, res) {
  const normalized = reqPath === '/' ? '/index.html' : reqPath;
  const safePath = path.normalize(normalized).replace(/^(\.\.[/\\])+/, '');
  const fullPath = path.join(ROOT_DIR, safePath);

  // 禁止访问项目目录外或 server/ 内部文件
  if (!fullPath.startsWith(ROOT_DIR + path.sep) || fullPath.startsWith(path.join(ROOT_DIR, 'server') + path.sep)) {
    res.writeHead(403, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('Forbidden');
    return;
  }

  fs.stat(fullPath, (err, stats) => {
    if (err || !stats.isFile()) {
      res.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' });
      res.end('Not Found');
      return;
    }
    const ext = path.extname(fullPath).toLowerCase();
    const contentType = MIME_TYPES[ext] || 'application/octet-stream';
    res.writeHead(200, { 'content-type': contentType, 'cache-control': 'no-cache' });
    fs.createReadStream(fullPath).pipe(res);
  });
}

function validateVenueInput(body) {
  const name = String(body.name || '').trim();
  const channel = String(body.channel || '').trim();
  if (!name) return { ok: false, error: '请填写场馆名称' };
  if (!channel) return { ok: false, error: '请填写官方预约渠道' };
  const rule = body.rule && typeof body.rule === 'object' ? body.rule : null;
  if (!rule) return { ok: false, error: '缺少放票规则' };

  const validCategory = ['museum', 'park', 'attraction'].includes(body.category)
    ? body.category
    : 'attraction';

  return {
    ok: true,
    venue: {
      id: body.id ? String(body.id).trim() : undefined,
      name,
      category: validCategory,
      district: String(body.district || '北京').trim() || '北京',
      channel,
      sourceUrl: String(body.sourceUrl || '').trim(),
      rule,
      ruleSummary: String(body.ruleSummary || '').trim() || Calc.buildRuleSummary(rule),
      tips: String(body.tips || '').trim(),
      verificationStatus: ['verified', 'manual', 'unverified'].includes(body.verificationStatus)
        ? body.verificationStatus
        : 'manual',
      lastVerified: String(body.lastVerified || '').trim()
    }
  };
}

function createAppServer(options) {
  const opts = options || {};
  const builtinList = Array.isArray(opts.builtinVenues) ? opts.builtinVenues : BUILTIN_VENUES;
  const db = opts.db || createDatabase(opts.dbPath, builtinList);
  const fetcher = opts.fetcher || fetchAndParseVenue;
  const nowFn = opts.nowFn || (() => Date.now());
  const rateLimitMs = Number(opts.rateLimitMs) || DEFAULT_RATE_LIMIT_MS;

  async function syncSingleVenue(venue, triggerType) {
    const nowMs = nowFn();
    const nowIso = new Date(nowMs).toISOString();
    const todayStr = Calc.formatBeijingDate(nowMs);
    const fallbackMessage = buildFallbackMessage(venue.name);

    if (!venue.sourceUrl) {
      return {
        venueId: venue.id,
        venueName: venue.name,
        status: 'skipped',
        message: fallbackMessage,
        reason: '未配置官方公开页面链接'
      };
    }

    const res = await fetcher(venue.name, venue.sourceUrl);
    if (res.ok && res.rule) {
      const mergedRule = Object.assign({}, venue.rule, res.rule, {
        openOverrides: Array.isArray(venue.rule.openOverrides) ? venue.rule.openOverrides : [],
        closedOverrides: Array.isArray(venue.rule.closedOverrides) ? venue.rule.closedOverrides : []
      });
      const updated = db.updateVenueSyncStatus(venue.id, {
        rule: mergedRule,
        ruleSummary: Calc.buildRuleSummary(mergedRule),
        sourceUrl: res.finalUrl || venue.sourceUrl,
        verificationStatus: 'verified',
        lastVerified: todayStr,
        lastSyncedAt: nowIso,
        lastSyncStatus: 'ok',
        lastSyncError: ''
      });
      db.addSyncLog({
        venueId: venue.id,
        venueName: venue.name,
        triggerType,
        sourceUrl: res.finalUrl || venue.sourceUrl,
        status: 'ok',
        rawExcerpt: res.excerpt || '',
        parsedRule: mergedRule
      });
      return {
        venueId: venue.id,
        venueName: venue.name,
        status: 'ok',
        message: '已更新官方预约规则',
        excerpt: res.excerpt || '',
        venue: updated
      };
    }

    // 失败时保留旧规则，不覆盖
    const updated = db.updateVenueSyncStatus(venue.id, {
      lastSyncedAt: nowIso,
      lastSyncStatus: 'failed',
      lastSyncError: res.message || fallbackMessage
    });
    db.addSyncLog({
      venueId: venue.id,
      venueName: venue.name,
      triggerType,
      sourceUrl: venue.sourceUrl,
      status: 'failed',
      rawExcerpt: res.excerpt || '',
      errorMessage: res.reason || res.message || fallbackMessage
    });
    return {
      venueId: venue.id,
      venueName: venue.name,
      status: 'failed',
      message: res.message || fallbackMessage,
      reason: res.reason || '',
      excerpt: res.excerpt || '',
      venue: updated
    };
  }

  function getSyncMeta() {
    const daily = db.getState('last_daily_sync_date');
    const lastFetch = db.getState('last_fetch_ms');
    return {
      lastDailySyncDate: daily ? daily.value : '',
      lastFetchMs: lastFetch ? Number(lastFetch.value) : 0,
      rateLimitWindowSec: Math.round(rateLimitMs / 1000)
    };
  }

  const server = http.createServer(async (req, res) => {
    const urlObj = new URL(req.url || '/', `http://${req.headers.host || '127.0.0.1'}`);
    const pathname = urlObj.pathname;
    const method = (req.method || 'GET').toUpperCase();

    if (!pathname.startsWith('/api/')) {
      if (method !== 'GET' && method !== 'HEAD') {
        res.writeHead(405, { 'content-type': 'text/plain; charset=utf-8' });
        res.end('Method Not Allowed');
        return;
      }
      serveStaticFile(pathname, res);
      return;
    }

    try {
      // GET /api/health
      if (method === 'GET' && pathname === '/api/health') {
        sendJson(res, 200, { ok: true, mode: 'local-server', syncMeta: getSyncMeta() });
        return;
      }

      // GET /api/venues
      if (method === 'GET' && pathname === '/api/venues') {
        sendJson(res, 200, {
          ok: true,
          venues: db.listVenues(),
          syncMeta: getSyncMeta()
        });
        return;
      }

      // GET /api/sync/logs
      if (method === 'GET' && pathname === '/api/sync/logs') {
        const limit = Number(urlObj.searchParams.get('limit')) || 20;
        sendJson(res, 200, { ok: true, logs: db.getRecentLogs(limit) });
        return;
      }

      // POST /api/venues/discover  场景(1)：用户首次添加场馆时尝试抓取官方信息
      if (method === 'POST' && pathname === '/api/venues/discover') {
        const body = await readJsonBody(req);
        const venueName = String(body.name || '').trim();
        const sourceUrl = String(body.sourceUrl || '').trim();
        if (!venueName) {
          sendJson(res, 400, { ok: false, message: '请先填写场馆名称' });
          return;
        }

        const result = await fetcher(venueName, sourceUrl);
        db.addSyncLog({
          venueName,
          triggerType: 'discover',
          sourceUrl,
          status: result.ok ? 'ok' : 'failed',
          rawExcerpt: result.excerpt || '',
          parsedRule: result.rule || null,
          errorMessage: result.ok ? '' : (result.reason || result.message)
        });

        sendJson(res, 200, {
          ok: result.ok,
          message: result.ok ? result.message : buildFallbackMessage(venueName),
          reason: result.reason || '',
          finalUrl: result.finalUrl || sourceUrl,
          excerpt: result.excerpt || '',
          rule: result.rule || null,
          ruleSummary: result.rule ? Calc.buildRuleSummary(result.rule) : ''
        });
        return;
      }

      // POST /api/venues  新增或编辑场馆
      if (method === 'POST' && pathname === '/api/venues') {
        const body = await readJsonBody(req);
        const check = validateVenueInput(body);
        if (!check.ok) {
          sendJson(res, 400, { ok: false, message: check.error });
          return;
        }
        const dup = db.getVenueByName(check.venue.name);
        if (dup && dup.id !== check.venue.id) {
          sendJson(res, 409, { ok: false, message: '已存在同名场馆，请修改名称或直接编辑原场馆' });
          return;
        }
        const saved = db.upsertVenue(check.venue);
        sendJson(res, 200, { ok: true, venue: saved, venues: db.listVenues() });
        return;
      }

      // DELETE /api/venues/:id  删除自定义场馆
      if (method === 'DELETE' && pathname.startsWith('/api/venues/')) {
        const id = decodeURIComponent(pathname.slice('/api/venues/'.length));
        const resDel = db.deleteCustomVenue(id);
        if (!resDel.deleted) {
          const status = resDel.reason === 'builtin_protected' ? 403 : 404;
          const msg = resDel.reason === 'builtin_protected'
            ? '内置场馆不可删除'
            : '场馆不存在';
          sendJson(res, status, { ok: false, message: msg });
          return;
        }
        sendJson(res, 200, { ok: true, deletedId: id, venues: db.listVenues() });
        return;
      }

      // POST /api/sync/daily-open  场景(2)：当天首次打开自动同步一次
      if (method === 'POST' && pathname === '/api/sync/daily-open') {
        const nowMs = nowFn();
        const todayStr = Calc.formatBeijingDate(nowMs);
        const gate = db.tryAcquireDailySync(todayStr, nowMs);
        if (!gate.shouldSync) {
          sendJson(res, 200, {
            ok: true,
            triggered: false,
            skipped: true,
            reason: 'already_synced_today',
            message: `今日（${todayStr}）已自动同步过`,
            venues: db.listVenues(),
            syncMeta: getSyncMeta()
          });
          return;
        }

        const venuesWithSource = db.listVenues().filter((v) => Boolean(v.sourceUrl));
        const results = [];
        for (const v of venuesWithSource) {
          results.push(await syncSingleVenue(v, 'daily_open'));
        }
        const okCount = results.filter((r) => r.status === 'ok').length;
        const failCount = results.filter((r) => r.status === 'failed').length;
        sendJson(res, 200, {
          ok: true,
          triggered: true,
          skipped: false,
          date: todayStr,
          summary: { total: results.length, ok: okCount, failed: failCount },
          results,
          venues: db.listVenues(),
          syncMeta: getSyncMeta()
        });
        return;
      }

      // POST /api/sync/manual  场景(3)：手动同步（全局 1 分钟最多实时抓取 1 次）
      if (method === 'POST' && pathname === '/api/sync/manual') {
        const body = await readJsonBody(req);
        const nowMs = nowFn();
        const gate = db.tryAcquireRateLimit(nowMs, rateLimitMs);
        if (!gate.allowed) {
          sendJson(
            res,
            429,
            {
              ok: false,
              code: 'RATE_LIMITED',
              message: '请求过于频繁，请一分钟后再试',
              retryAfterSec: gate.retryAfterSec
            },
            { 'retry-after': String(gate.retryAfterSec) }
          );
          return;
        }

        if (body.venueId) {
          const target = db.getVenueById(String(body.venueId));
          if (!target) {
            sendJson(res, 404, { ok: false, message: '场馆不存在' });
            return;
          }
          const single = await syncSingleVenue(target, 'manual');
          sendJson(res, 200, {
            ok: single.status === 'ok',
            message: single.message,
            results: [single],
            venues: db.listVenues(),
            syncMeta: getSyncMeta()
          });
          return;
        }

        const venuesWithSource = db.listVenues().filter((v) => Boolean(v.sourceUrl));
        const results = [];
        for (const v of venuesWithSource) {
          results.push(await syncSingleVenue(v, 'manual'));
        }
        const okCount = results.filter((r) => r.status === 'ok').length;
        const failCount = results.filter((r) => r.status === 'failed').length;
        sendJson(res, 200, {
          ok: true,
          message:
            results.length === 0
              ? '当前没有配置官方链接的场馆，请手动添加或补充链接'
              : `同步完成：成功 ${okCount} 个，未能自动获取 ${failCount} 个`,
          summary: { total: results.length, ok: okCount, failed: failCount },
          results,
          venues: db.listVenues(),
          syncMeta: getSyncMeta()
        });
        return;
      }

      sendJson(res, 404, { ok: false, message: '接口不存在' });
    } catch (err) {
      const status = err && err.statusCode ? err.statusCode : 500;
      sendJson(res, status, {
        ok: false,
        message: (err && err.message) || '服务端处理异常'
      });
    }
  });

  return { server, db, close: () => new Promise((resolve) => server.close(() => { db.close(); resolve(); })) };
}

if (require.main === module) {
  const host = process.env.HOST || DEFAULT_HOST;
  const port = Number(process.env.PORT) || DEFAULT_PORT;
  const { server } = createAppServer();
  server.listen(port, host, () => {
    console.log(`Beijing Booking Helper local server running at http://${host}:${port}`);
  });
}

module.exports = { createAppServer, DEFAULT_HOST, DEFAULT_PORT };
