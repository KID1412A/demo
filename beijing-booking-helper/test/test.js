'use strict';

const assert = require('assert');
const { BUILTIN_VENUES } = require('../js/venues.js');
const Calc = require('../js/calculator.js');
const Ics = require('../js/ics.js');
const Storage = require('../js/storage.js');

const palace = BUILTIN_VENUES.find((v) => v.id === 'palace-museum');
const national = BUILTIN_VENUES.find((v) => v.id === 'national-museum');
const summerPalace = BUILTIN_VENUES.find((v) => v.id === 'summer-palace');

// 1. 验证北京时间构造与格式化（2026-12-18 10:30 北京时间，周五）
const nowMs = Calc.beijingToMs(2026, 12, 18, 10, 30, 0);
assert.strictEqual(Calc.formatBeijingDateTime(nowMs), '2026-12-18 10:30');
assert.strictEqual(Calc.formatBeijingDate(nowMs), '2026-12-18');

// 2. 验证故宫「今天能约」：提前 7 天 20:00 放票、不含当日、周一闭馆
// 12-18 10:30 时，12-25 尚未到 20:00，所以可约 12-19, 12-20, (12-21周一闭馆), 12-22, 12-23, 12-24
const palaceToday = Calc.computeTodaySummary(palace, new Date(nowMs));
assert.deepStrictEqual(palaceToday.bookableDates, [
  '2026-12-19',
  '2026-12-20',
  '2026-12-22',
  '2026-12-23',
  '2026-12-24'
]);
assert.deepStrictEqual(palaceToday.closedInRange, ['2026-12-21']);
assert.strictEqual(palaceToday.nextRelease.visitDate, '2026-12-25');
assert.strictEqual(palaceToday.nextRelease.openDateTimeStr, '2026-12-18 20:00');
assert.strictEqual(palaceToday.nextRelease.isToday, true);

// 3. 验证晚于 20:00 后，12-25 进入可约，下一次放票变为 12-19 20:00 放 12-26
const eveningMs = Calc.beijingToMs(2026, 12, 18, 20, 5, 0);
const palaceEvening = Calc.computeTodaySummary(palace, new Date(eveningMs));
assert.ok(palaceEvening.bookableDates.includes('2026-12-25'));
assert.strictEqual(palaceEvening.nextRelease.visitDate, '2026-12-26');
assert.strictEqual(palaceEvening.nextRelease.openDateTimeStr, '2026-12-19 20:00');

// 4. 验证「选日期反推」：选 2027-01-01（周五）
const palaceNewYear = Calc.computeTargetDateStatus(palace, '2027-01-01', new Date(nowMs));
assert.strictEqual(palaceNewYear.status, 'upcoming');
assert.strictEqual(palaceNewYear.openDateTimeStr, '2026-12-25 20:00');

const nationalNewYear = Calc.computeTargetDateStatus(national, '2027-01-01', new Date(nowMs));
assert.strictEqual(nationalNewYear.status, 'upcoming');
assert.strictEqual(nationalNewYear.openDateTimeStr, '2026-12-25 17:00');

// 5. 验证闭馆日判断：2026-12-21 为周一
const palaceMonday = Calc.computeTargetDateStatus(palace, '2026-12-21', new Date(nowMs));
assert.strictEqual(palaceMonday.status, 'closed');

// 6. 验证支持当日预约的公园（颐和园）
const spSameDay = Calc.computeTargetDateStatus(summerPalace, '2026-12-18', new Date(nowMs));
assert.strictEqual(spSameDay.status, 'open');

// 7. 验证 .ics 生成（UTC 时间 = 北京时间 - 8 小时，12-25 20:00 BJT = 12-25 12:00Z）
const ics = Ics.generateIcsContent(
  [
    {
      venueId: palace.id,
      venueName: palace.name,
      visitDate: '2027-01-01',
      openMs: palaceNewYear.openMs,
      openDateTimeStr: palaceNewYear.openDateTimeStr,
      channel: palace.channel,
      tips: palace.tips
    }
  ],
  15,
  nowMs
);
assert.ok(ics.includes('BEGIN:VCALENDAR'));
assert.ok(ics.includes('DTSTART:20261225T120000Z'));
assert.ok(ics.includes('DTEND:20261225T121500Z'));
assert.ok(ics.includes('TRIGGER:-PT15M'));
assert.ok(ics.includes('END:VCALENDAR'));

// 8. 法定节假日遇到周一闭馆：默认豁免，可单独关闭豁免
const palaceLaborDay = Calc.computeTargetDateStatus(palace, '2027-05-03', new Date(nowMs));
assert.strictEqual(palaceLaborDay.status, 'upcoming');
assert.strictEqual(palaceLaborDay.holidayName, '劳动节假期');
assert.ok(palaceLaborDay.detailText.includes('照常开放'));

const memorial = BUILTIN_VENUES.find((v) => v.id === 'chairman-mao-memorial');
const memorialLaborDay = Calc.computeTargetDateStatus(memorial, '2027-05-03', new Date(nowMs));
assert.strictEqual(memorialLaborDay.status, 'closed');

// 9. 支持按完整日期注入农历节假日或国务院调休安排
const adjustedHoliday = { '2026-12-21': { name: '测试调休假期', isHoliday: true } };
const palaceAdjusted = Calc.computeTargetDateStatus(
  palace,
  '2026-12-21',
  new Date(nowMs),
  adjustedHoliday
);
assert.strictEqual(palaceAdjusted.status, 'open');
assert.strictEqual(palaceAdjusted.holidayName, '测试调休假期');

// 10. 临时开放优先于常规闭馆；临时闭馆优先级最高
const overrideVenue = {
  ...palace,
  id: 'override-test',
  rule: {
    ...palace.rule,
    openOverrides: ['2026-12-21', '2027-05-03'],
    closedOverrides: ['2027-05-03']
  }
};
const temporaryOpen = Calc.computeTargetDateStatus(overrideVenue, '2026-12-21', new Date(nowMs));
assert.strictEqual(temporaryOpen.status, 'open');
assert.ok(temporaryOpen.detailText.includes('临时开放'));
const temporaryClosed = Calc.computeTargetDateStatus(overrideVenue, '2027-05-03', new Date(nowMs));
assert.strictEqual(temporaryClosed.status, 'closed');
assert.ok(temporaryClosed.detailText.includes('临时闭馆'));

// 11. 按周集中放票：以下周一所在周为基准，反推上一周的周一放票
const weeklyVenue = {
  id: 'weekly-test',
  name: '按周放票测试馆',
  rule: {
    type: 'weekly_batch',
    weeksAhead: 1,
    openWeekday: 1,
    openTime: '09:30',
    closedWeekdays: [],
    allowSameDay: false
  }
};
const weeklyStatus = Calc.computeTargetDateStatus(weeklyVenue, '2027-01-08', new Date(nowMs));
assert.strictEqual(weeklyStatus.status, 'upcoming');
assert.strictEqual(weeklyStatus.openDateTimeStr, '2026-12-28 09:30');
assert.ok(Calc.buildRuleSummary(weeklyVenue.rule).includes('每周一 09:30'));

// 12. 提前 0 天放票不能被默认值 7 天覆盖
const sameDayVenue = {
  id: 'same-day-test',
  name: '当日放票测试馆',
  rule: {
    type: 'rolling_days',
    advanceDays: 0,
    openTime: '09:00',
    allowSameDay: true,
    sameDayCutoff: '16:00',
    closedWeekdays: []
  }
};
const beforeSameDayOpen = Calc.computeTargetDateStatus(
  sameDayVenue,
  '2026-12-18',
  new Date(Calc.beijingToMs(2026, 12, 18, 8, 0, 0))
);
assert.strictEqual(beforeSameDayOpen.status, 'upcoming');
assert.strictEqual(beforeSameDayOpen.openDateTimeStr, '2026-12-18 09:00');
const afterSameDayOpen = Calc.computeTargetDateStatus(sameDayVenue, '2026-12-18', new Date(nowMs));
assert.strictEqual(afterSameDayOpen.status, 'open');

// 13. 无效日期、过去日期与已过预约截止时间
assert.strictEqual(Calc.computeTargetDateStatus(palace, '2026-02-30', new Date(nowMs)).status, 'invalid');
assert.strictEqual(Calc.computeTargetDateStatus(palace, '2026-12-17', new Date(nowMs)).status, 'past');
assert.strictEqual(Calc.computeTargetDateStatus(palace, '2026-12-18', new Date(nowMs)).status, 'expired');

// 14. 批量 .ics：生成两个事件，转义特殊字符，支持准点提醒
const batchIcs = Ics.generateIcsContent(
  [
    {
      venueId: 'escape-test',
      venueName: '测试,馆;一号\n分馆',
      visitDate: '2027-01-01',
      openMs: palaceNewYear.openMs,
      openDateTimeStr: palaceNewYear.openDateTimeStr,
      channel: '官方,小程序;测试'
    },
    {
      venueId: national.id,
      venueName: national.name,
      visitDate: '2027-01-01',
      openMs: nationalNewYear.openMs,
      openDateTimeStr: nationalNewYear.openDateTimeStr,
      channel: national.channel
    }
  ],
  0,
  nowMs
);
assert.strictEqual((batchIcs.match(/BEGIN:VEVENT/g) || []).length, 2);
assert.ok(batchIcs.includes('测试\\,馆\\;一号\\n分馆'));
assert.ok(batchIcs.includes('官方\\,小程序\\;测试'));
assert.ok(batchIcs.includes('TRIGGER:-PT0M'));
assert.strictEqual(Ics.generateIcsContent([], 10, nowMs), '');

// 15. 自定义场馆：新增、编辑、与内置场馆合并、删除及收藏清理
const memoryStorage = new Map();
global.localStorage = {
  getItem(key) {
    return memoryStorage.has(key) ? memoryStorage.get(key) : null;
  },
  setItem(key, value) {
    memoryStorage.set(key, String(value));
  },
  removeItem(key) {
    memoryStorage.delete(key);
  },
  clear() {
    memoryStorage.clear();
  }
};

try {
  const created = Storage.upsertCustomVenue({
    name: '自定义测试馆',
    category: 'museum',
    district: '测试区',
    channel: '测试官方渠道',
    rule: sameDayVenue.rule
  });
  assert.ok(created.id.startsWith('custom-'));
  assert.strictEqual(created.isCustom, true);
  assert.strictEqual(Storage.getCustomVenues().length, 1);

  Storage.upsertCustomVenue({ ...created, name: '自定义测试馆（已编辑）' });
  assert.strictEqual(Storage.getCustomVenues().length, 1);
  assert.strictEqual(Storage.getCustomVenues()[0].name, '自定义测试馆（已编辑）');

  Storage.toggleFavorite(created.id);
  assert.deepStrictEqual(Storage.getFavorites(), [created.id]);
  assert.strictEqual(Storage.saveLeadMinutes(15), 15);
  assert.strictEqual(Storage.getLeadMinutes(), 15);
  assert.strictEqual(Storage.saveLeadMinutes(99), 10);

  const merged = Storage.getAllVenues(BUILTIN_VENUES);
  assert.strictEqual(merged.length, BUILTIN_VENUES.length + 1);
  assert.strictEqual(merged[0].id, created.id);
  assert.strictEqual(merged[0].isCustom, true);

  Storage.deleteCustomVenue(created.id);
  assert.strictEqual(Storage.getCustomVenues().length, 0);
  assert.deepStrictEqual(Storage.getFavorites(), []);
} finally {
  delete global.localStorage;
}

console.log('ALL TESTS PASSED');
