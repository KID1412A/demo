'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { BUILTIN_VENUES } = require('../js/venues.js');
const Calc = require('../js/calculator.js');
const {
  buildFallbackMessage,
  isPrivateIp,
  validatePublicUrl,
  parseBookingRuleFromText,
  fetchAndParseVenue
} = require('../server/fetcher.js');
const { createAppServer } = require('../server/index.js');

async function startTestServer(options) {
  const app = createAppServer(Object.assign({ dbPath: ':memory:' }, options || {}));
  await new Promise((resolve) => app.server.listen(0, '127.0.0.1', resolve));
  const addr = app.server.address();
  const baseUrl = `http://127.0.0.1:${addr.port}`;
  return { app, baseUrl };
}

async function reqJson(baseUrl, pathname, method, body) {
  const res = await fetch(`${baseUrl}${pathname}`, {
    method: method || 'GET',
    headers: body ? { 'content-type': 'application/json' } : undefined,
    body: body ? JSON.stringify(body) : undefined
  });
  const data = await res.json();
  return { status: res.status, headers: res.headers, data };
}

test('fetcher: blocks non-HTTPS, localhost, private IPs and credentials', async () => {
  assert.equal(isPrivateIp('127.0.0.1'), true);
  assert.equal(isPrivateIp([10, 0, 0, 8].join('.')), true);
  assert.equal(isPrivateIp([192, 168, 1, 1].join('.')), true);
  assert.equal(isPrivateIp([172, 16, 0, 5].join('.')), true);
  assert.equal(isPrivateIp('169.254.169.254'), true);
  assert.equal(isPrivateIp('::1'), true);
  assert.equal(isPrivateIp('8.8.8.8'), false);

  for (const badUrl of [
    'http://www.dpm.org.cn/Visit.html',
    'https://localhost/test',
    'https://127.0.0.1/test',
    `https://${[192, 168, 1, 10].join('.')}/test`,
    'https://user:pass@example.com/page',
    'not-a-url'
  ]) {
    const check = await validatePublicUrl(badUrl);
    assert.equal(check.ok, false, `should reject ${badUrl}`);
  }
});

test('fetcher: parses complete official text and rejects incomplete text with fallback message', async () => {
  const parsed = parseBookingRuleFromText(
    '1.实行网络实名售检票，参观须提前订票，最早可于参观7日前18:00开始预订。每周一闭馆（法定节假日除外）。参观当日不售票。'
  );
  assert.equal(parsed.complete, true);
  assert.equal(parsed.rule.advanceDays, 7);
  assert.equal(parsed.rule.openTime, '18:00');
  assert.deepEqual(parsed.rule.closedWeekdays, [1]);
  assert.equal(parsed.rule.allowSameDay, false);

  const labelStyle = parseBookingRuleFromText(
    '闭馆时间： 星期一（国家法定节假日除外）。最早可于参观7日前18:00开始预订。'
  );
  assert.equal(labelStyle.complete, true);
  assert.deepEqual(labelStyle.rule.closedWeekdays, [1]);

  const palaceStyle = parseBookingRuleFromText(
    '故宫博物院不售当日票，门票及展览须于参观前7日20:00开始预约。故宫博物院周一闭馆（法定节假日除外）。'
  );
  assert.equal(palaceStyle.complete, true);
  assert.equal(palaceStyle.rule.advanceDays, 7);
  assert.equal(palaceStyle.rule.openTime, '20:00');
  assert.deepEqual(palaceStyle.rule.closedWeekdays, [1]);
  assert.equal(palaceStyle.rule.allowSameDay, false);

  const nationalStyle = parseBookingRuleFromText(
    '观众可提前7日内在国家博物馆官网预约。预约放票时间为每日17:00。周一闭馆（法定节假日除外）。'
  );
  assert.equal(nationalStyle.complete, true);
  assert.equal(nationalStyle.rule.advanceDays, 7);
  assert.equal(nationalStyle.rule.openTime, '17:00');
  assert.deepEqual(nationalStyle.rule.closedWeekdays, [1]);

  const pgmStyle = parseBookingRuleFromText(
    '网上购票，最早可于参观十日前 20 : 00 开始预订。每周一闭馆（法定节假日除外）。'
  );
  assert.equal(pgmStyle.complete, true);
  assert.equal(pgmStyle.rule.advanceDays, 10);
  assert.equal(pgmStyle.rule.openTime, '20:00');
  assert.deepEqual(pgmStyle.rule.closedWeekdays, [1]);

  const nnhmStyle = parseBookingRuleFromText(
    '开放时间：9:00-17:00（16:30后停止入馆），周一例行闭馆（国家法定节假日除外）。个人观众请提前 3日在国家自然博物馆官方网站或微信公众号进行预约，每日11:00更新。'
  );
  assert.equal(nnhmStyle.complete, true);
  assert.equal(nnhmStyle.rule.advanceDays, 3);
  assert.equal(nnhmStyle.rule.openTime, '11:00');
  assert.deepEqual(nnhmStyle.rule.closedWeekdays, [1]);

  const incomplete = parseBookingRuleFromText('开放时间 9:00-17:00，每周一闭馆。');
  assert.equal(incomplete.complete, false);
  assert.equal(incomplete.rule, null);

  const missingUrl = await fetchAndParseVenue('国家博物馆', '');
  assert.equal(missingUrl.ok, false);
  assert.equal(missingUrl.message, buildFallbackMessage('国家博物馆'));
  assert.equal(missingUrl.message, '当前无法自动获取国家博物馆的预约信息，请手动添加');

  const incompleteFetch = await fetchAndParseVenue('恭王府博物馆', 'https://example.com/notice', {
    allowLocalForTest: true,
    fetchImpl: async () => ({
      status: 200,
      headers: new Headers(),
      text: async () => '<html><body>每周一闭馆（法定节假日除外）</body></html>'
    })
  });
  assert.equal(incompleteFetch.ok, false);
  assert.equal(incompleteFetch.message, '当前无法自动获取恭王府博物馆的预约信息，请手动添加');
});

test('server: discover, daily-open, 1-minute manual rate limit (429), CRUD and static protection', async () => {
  let currentMs = Calc.beijingToMs(2026, 12, 21, 9, 0, 0);
  let fetchCalls = [];

  const testVenues = [
    {
      ...BUILTIN_VENUES.find((v) => v.id === 'china-science-museum'),
      sourceUrl: 'https://cstm.org.cn/'
    },
    {
      ...BUILTIN_VENUES.find((v) => v.id === 'prince-gong-mansion'),
      sourceUrl: 'https://www.pgm.org.cn/'
    }
  ];

  const mockFetcher = async (venueName, sourceUrl) => {
    fetchCalls.push({ venueName, sourceUrl, at: currentMs });
    if (sourceUrl.includes('cstm.org.cn')) {
      return {
        ok: true,
        message: '已自动提取官方预约规则，请核对后保存',
        finalUrl: sourceUrl,
        excerpt: '最早可于参观7日前18:00开始预订',
        rule: {
          type: 'rolling_days',
          advanceDays: 7,
          openTime: '18:00',
          allowSameDay: false,
          closedWeekdays: [1],
          openOnHolidays: true,
          openOverrides: [],
          closedOverrides: []
        }
      };
    }
    return {
      ok: false,
      message: buildFallbackMessage(venueName),
      reason: '页面未包含完整的提前天数与精确放票时分',
      excerpt: '每周一闭馆',
      rule: null
    };
  };

  const { app, baseUrl } = await startTestServer({
    builtinVenues: testVenues,
    fetcher: mockFetcher,
    nowFn: () => currentMs,
    rateLimitMs: 60_000
  });

  try {
    // 0. 初始状态：内置场馆均为 unverified 且无虚假核对日期
    const initial = await reqJson(baseUrl, '/api/venues');
    assert.equal(initial.status, 200);
    assert.equal(initial.data.venues.length, 2);
    for (const v of initial.data.venues) {
      assert.equal(v.verificationStatus, 'unverified');
      assert.equal(v.lastVerified, '');
    }

    // 1. 静态文件安全边界：禁止读取 server/ 内部文件
    const forbidden = await fetch(`${baseUrl}/server/db.js`);
    assert.equal(forbidden.status, 403);

    // 2. 场景(1)：首次添加场馆自动获取（成功 + 失败兜底）
    const discOk = await reqJson(baseUrl, '/api/venues/discover', 'POST', {
      name: '科技馆测试',
      sourceUrl: 'https://cstm.org.cn/'
    });
    assert.equal(discOk.status, 200);
    assert.equal(discOk.data.ok, true);
    assert.equal(discOk.data.rule.advanceDays, 7);
    assert.equal(discOk.data.rule.openTime, '18:00');

    const discFail = await reqJson(baseUrl, '/api/venues/discover', 'POST', {
      name: '测试闭源馆',
      sourceUrl: 'https://www.pgm.org.cn/'
    });
    assert.equal(discFail.status, 200);
    assert.equal(discFail.data.ok, false);
    assert.equal(discFail.data.message, '当前无法自动获取测试闭源馆的预约信息，请手动添加');

    // 3. 新增、删除自定义场馆，内置场馆受保护
    const created = await reqJson(baseUrl, '/api/venues', 'POST', {
      name: '北京古代建筑博物馆',
      category: 'museum',
      district: '西城区',
      channel: '微信公众号「北京古代建筑博物馆」',
      rule: {
        type: 'rolling_days',
        advanceDays: 7,
        openTime: '00:00',
        allowSameDay: true,
        sameDayCutoff: '16:00',
        closedWeekdays: [1],
        openOnHolidays: true
      }
    });
    assert.equal(created.status, 200);
    assert.equal(created.data.venue.isCustom, true);

    const delBuiltin = await reqJson(baseUrl, '/api/venues/china-science-museum', 'DELETE');
    assert.equal(delBuiltin.status, 403);

    const delCustom = await reqJson(
      baseUrl,
      `/api/venues/${encodeURIComponent(created.data.venue.id)}`,
      'DELETE'
    );
    assert.equal(delCustom.status, 200);

    // 4. 场景(2)：当天首次打开自动同步，第二次跳过
    fetchCalls = [];
    const daily1 = await reqJson(baseUrl, '/api/sync/daily-open', 'POST', {});
    assert.equal(daily1.status, 200);
    assert.equal(daily1.data.triggered, true);
    assert.equal(daily1.data.summary.ok, 1);
    assert.equal(daily1.data.summary.failed, 1);
    assert.equal(fetchCalls.length, 2);

    const sci = daily1.data.venues.find((v) => v.id === 'china-science-museum');
    const pgm = daily1.data.venues.find((v) => v.id === 'prince-gong-mansion');
    assert.equal(sci.verificationStatus, 'verified');
    assert.equal(sci.lastVerified, '2026-12-21');
    // 失败时保留旧规则不覆盖
    assert.equal(pgm.rule.advanceDays, 10);
    assert.equal(pgm.lastSyncStatus, 'failed');

    const daily2 = await reqJson(baseUrl, '/api/sync/daily-open', 'POST', {});
    assert.equal(daily2.status, 200);
    assert.equal(daily2.data.skipped, true);
    assert.equal(fetchCalls.length, 2);

    // 5. 场景(3)：手动同步在 1 分钟内被 429 拦截，不发外部抓取
    currentMs += 15_000;
    const manualBlocked = await reqJson(baseUrl, '/api/sync/manual', 'POST', {});
    assert.equal(manualBlocked.status, 429);
    assert.equal(manualBlocked.data.code, 'RATE_LIMITED');
    assert.equal(manualBlocked.data.message, '请求过于频繁，请一分钟后再试');
    assert.ok(Number(manualBlocked.headers.get('retry-after')) >= 40);
    assert.equal(fetchCalls.length, 2);

    // 超过 1 分钟后允许再次手动抓取
    currentMs += 50_000;
    const manualAllowed = await reqJson(baseUrl, '/api/sync/manual', 'POST', {});
    assert.equal(manualAllowed.status, 200);
    assert.equal(manualAllowed.data.summary.total, 2);
    assert.equal(fetchCalls.length, 4);

    // 6. 次日首次打开重新触发自动同步
    currentMs = Calc.beijingToMs(2026, 12, 22, 8, 30, 0);
    const nextDay = await reqJson(baseUrl, '/api/sync/daily-open', 'POST', {});
    assert.equal(nextDay.status, 200);
    assert.equal(nextDay.data.triggered, true);
    assert.equal(fetchCalls.length, 6);
  } finally {
    await app.close();
  }
});

test('db: seedBuiltinVenues refreshes unverified built-ins without overwriting verified or manual venues', () => {
  const { createDatabase } = require('../server/db.js');
  const fs = require('node:fs');
  const os = require('node:os');
  const path = require('node:path');
  const tmpFile = path.join(os.tmpdir(), `bj-booking-seed-${Date.now()}.sqlite`);

  try {
    const v1 = [
      {
        id: 'capital-museum',
        name: '首都博物馆',
        category: 'museum',
        district: '西城区',
        channel: '旧渠道',
        sourceUrl: 'https://www.capitalmuseum.org.cn/',
        rule: { type: 'rolling_days', advanceDays: 7, openTime: '00:00', closedWeekdays: [1] },
        ruleSummary: '旧规则',
        verificationStatus: 'unverified',
        lastVerified: ''
      },
      {
        id: 'palace-museum',
        name: '故宫博物院',
        category: 'museum',
        district: '东城区',
        channel: '旧渠道',
        sourceUrl: 'https://www.dpm.org.cn/Visit.html',
        rule: { type: 'rolling_days', advanceDays: 7, openTime: '20:00', closedWeekdays: [1] },
        ruleSummary: '旧规则',
        verificationStatus: 'unverified',
        lastVerified: ''
      }
    ];

    const db1 = createDatabase(tmpFile, v1);
    // 手动将故宫标记为 manual，模拟用户已手动维护
    db1.upsertVenue({
      ...v1[1],
      sourceUrl: 'https://custom.example.com/palace',
      verificationStatus: 'manual',
      lastVerified: '2026-12-21'
    });
    db1.close();

    const v2 = [
      {
        ...v1[0],
        sourceUrl: 'https://www.capitalmuseum.org.cn/visit',
        rule: { type: 'rolling_days', advanceDays: 7, openTime: '00:00', closedWeekdays: [2] },
        ruleSummary: '新规则：周二闭馆'
      },
      {
        ...v1[1],
        sourceUrl: 'https://www.dpm.org.cn/singles_detail/259831.html',
        ruleSummary: '新默认规则'
      }
    ];

    const db2 = createDatabase(tmpFile, v2);
    const capital = db2.getVenueById('capital-museum');
    const palace = db2.getVenueById('palace-museum');
    assert.equal(capital.sourceUrl, 'https://www.capitalmuseum.org.cn/visit');
    assert.deepEqual(capital.rule.closedWeekdays, [2]);
    assert.equal(palace.verificationStatus, 'manual');
    assert.equal(palace.sourceUrl, 'https://custom.example.com/palace');
    db2.close();
  } finally {
    fs.rmSync(tmpFile, { force: true });
    fs.rmSync(`${tmpFile}-wal`, { force: true });
    fs.rmSync(`${tmpFile}-shm`, { force: true });
  }
});
