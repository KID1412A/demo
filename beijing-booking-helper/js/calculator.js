(function (root) {
  'use strict';

  const BEIJING_OFFSET_MS = 8 * 60 * 60 * 1000;
  const DAY_MS = 24 * 60 * 60 * 1000;
  const WEEKDAY_NAMES = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];

  function getHolidaySource() {
    if (typeof module !== 'undefined' && module.exports) {
      try {
        return require('./venues.js');
      } catch (_e) {
        return {};
      }
    }
    return root.BookingVenues || {};
  }

  function pad2(num) {
    return String(num).padStart(2, '0');
  }

  /**
   * 将任意 Date 或毫秒时间戳转换为北京时间各字段
   */
  function getBeijingParts(dateInput) {
    const ms = dateInput instanceof Date ? dateInput.getTime() : Number(dateInput);
    const shifted = new Date(ms + BEIJING_OFFSET_MS);
    return {
      year: shifted.getUTCFullYear(),
      month: shifted.getUTCMonth() + 1,
      day: shifted.getUTCDate(),
      hour: shifted.getUTCHours(),
      minute: shifted.getUTCMinutes(),
      second: shifted.getUTCSeconds(),
      weekday: shifted.getUTCDay()
    };
  }

  /**
   * 由北京时间年月日时分构造精确时间戳（毫秒）
   */
  function beijingToMs(year, month, day, hour, minute, second) {
    return (
      Date.UTC(year, month - 1, day, hour || 0, minute || 0, second || 0) -
      BEIJING_OFFSET_MS
    );
  }

  /**
   * 解析 YYYY-MM-DD 字符串
   */
  function parseDateStr(dateStr) {
    const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(dateStr || '').trim());
    if (!match) return null;
    const year = Number(match[1]);
    const month = Number(match[2]);
    const day = Number(match[3]);
    const check = new Date(Date.UTC(year, month - 1, day));
    if (
      check.getUTCFullYear() !== year ||
      check.getUTCMonth() + 1 !== month ||
      check.getUTCDate() !== day
    ) {
      return null;
    }
    return { year, month, day, weekday: check.getUTCDay() };
  }

  function parseTimeStr(timeStr) {
    const match = /^(\d{1,2}):(\d{2})$/.exec(String(timeStr || '00:00').trim());
    if (!match) return { hour: 0, minute: 0 };
    return { hour: Number(match[1]), minute: Number(match[2]) };
  }

  function formatDateStr(year, month, day) {
    return `${year}-${pad2(month)}-${pad2(day)}`;
  }

  function formatShortDate(dateStr) {
    const p = parseDateStr(dateStr);
    if (!p) return dateStr;
    return `${pad2(p.month)}-${pad2(p.day)}`;
  }

  function formatDateWithWeekday(dateStr) {
    const p = parseDateStr(dateStr);
    if (!p) return dateStr;
    return `${pad2(p.month)}月${pad2(p.day)}日 ${WEEKDAY_NAMES[p.weekday]}`;
  }

  function formatFullDateWithWeekday(dateStr) {
    const p = parseDateStr(dateStr);
    if (!p) return dateStr;
    return `${p.year}-${pad2(p.month)}-${pad2(p.day)}（${WEEKDAY_NAMES[p.weekday]}）`;
  }

  function formatBeijingDateTime(ms) {
    const p = getBeijingParts(ms);
    return `${p.year}-${pad2(p.month)}-${pad2(p.day)} ${pad2(p.hour)}:${pad2(p.minute)}`;
  }

  function formatBeijingDate(ms) {
    const p = getBeijingParts(ms);
    return formatDateStr(p.year, p.month, p.day);
  }

  function addDays(dateStr, deltaDays) {
    const p = parseDateStr(dateStr);
    if (!p) return null;
    const ms = Date.UTC(p.year, p.month - 1, p.day) + deltaDays * DAY_MS;
    const d = new Date(ms);
    return formatDateStr(d.getUTCFullYear(), d.getUTCMonth() + 1, d.getUTCDate());
  }

  function diffDays(dateStrA, dateStrB) {
    const a = parseDateStr(dateStrA);
    const b = parseDateStr(dateStrB);
    if (!a || !b) return 0;
    const msA = Date.UTC(a.year, a.month - 1, a.day);
    const msB = Date.UTC(b.year, b.month - 1, b.day);
    return Math.round((msA - msB) / DAY_MS);
  }

  /**
   * 查询某个日期是否为内置法定节假日
   */
  function getHolidayInfo(dateStr, holidayOverrides) {
    const p = parseDateStr(dateStr);
    if (!p) return null;
    const src = getHolidaySource();
    const specific = Object.assign({}, src.SPECIFIC_HOLIDAY_DATES || {}, holidayOverrides || {});
    if (Object.prototype.hasOwnProperty.call(specific, dateStr)) {
      const entry = specific[dateStr];
      if (!entry) return null;
      return typeof entry === 'string'
        ? { isHoliday: true, name: entry }
        : { isHoliday: Boolean(entry.isHoliday), name: entry.name || '法定节假日' };
    }
    const mmdd = `${pad2(p.month)}-${pad2(p.day)}`;
    const recurring = src.RECURRING_HOLIDAYS || {};
    if (recurring[mmdd]) {
      return { isHoliday: true, name: recurring[mmdd] };
    }
    return null;
  }

  /**
   * 综合判断某天是否闭馆，以及节假日/临时例外覆盖说明
   * 优先级：closedOverrides > openOverrides > (closedWeekdays + 节假日豁免)
   */
  function getDateClosureInfo(venue, dateStr, holidayOverrides) {
    const p = parseDateStr(dateStr);
    if (!p) return { closed: false, reason: '', holidayName: '', overridden: false };

    const rule = venue.rule || {};
    const closedOverrides = Array.isArray(rule.closedOverrides) ? rule.closedOverrides : [];
    const openOverrides = Array.isArray(rule.openOverrides) ? rule.openOverrides : [];
    const closedWeekdays = Array.isArray(rule.closedWeekdays) ? rule.closedWeekdays : [];
    const holiday = getHolidayInfo(dateStr, holidayOverrides);
    const holidayName = holiday && holiday.isHoliday ? holiday.name : '';

    if (closedOverrides.includes(dateStr)) {
      return {
        closed: true,
        reason: '该日期已配置为临时闭馆/暂停开放',
        holidayName,
        overridden: true
      };
    }

    if (openOverrides.includes(dateStr)) {
      return {
        closed: false,
        reason: '该日期已配置为临时开放',
        holidayName,
        overridden: true
      };
    }

    const isRegularClosed = closedWeekdays.includes(p.weekday);
    if (isRegularClosed) {
      const openOnHolidays = rule.openOnHolidays !== false;
      if (holidayName && openOnHolidays) {
        return {
          closed: false,
          reason: `${holidayName}期间照常开放（原${WEEKDAY_NAMES[p.weekday]}闭馆）`,
          holidayName,
          overridden: true
        };
      }
      return {
        closed: true,
        reason: `${WEEKDAY_NAMES[p.weekday]}常规闭馆（临时调休以官方公告为准）`,
        holidayName,
        overridden: false
      };
    }

    return {
      closed: false,
      reason: '',
      holidayName,
      overridden: false
    };
  }

  function isClosedDate(venue, dateStr, holidayOverrides) {
    return getDateClosureInfo(venue, dateStr, holidayOverrides).closed;
  }

  /**
   * 计算某个参观日对应的精确放票时间（毫秒时间戳）
   */
  function getOpenTimestampForVisitDate(venue, visitDateStr) {
    const rule = venue.rule || {};
    const { hour, minute } = parseTimeStr(rule.openTime || '00:00');

    if (rule.type === 'weekly_batch') {
      const p = parseDateStr(visitDateStr);
      if (!p) return null;
      const offsetToMonday = (p.weekday + 6) % 7;
      const mondayStr = addDays(visitDateStr, -offsetToMonday);
      const weeksAhead = Number(rule.weeksAhead || 1);
      const openWeekday = Number(rule.openWeekday != null ? rule.openWeekday : 1);
      const targetWeekMonday = addDays(mondayStr, -7 * weeksAhead);
      const openDayOffset = (openWeekday + 6) % 7;
      const openDateStr = addDays(targetWeekMonday, openDayOffset);
      const op = parseDateStr(openDateStr);
      return beijingToMs(op.year, op.month, op.day, hour, minute, 0);
    }

    const advanceDays = Number(rule.advanceDays != null ? rule.advanceDays : 7);
    const openDateStr = addDays(visitDateStr, -advanceDays);
    const op = parseDateStr(openDateStr);
    return beijingToMs(op.year, op.month, op.day, hour, minute, 0);
  }

  /**
   * 计算某个参观日的预约截止时间（若允许当日预约则按 sameDayCutoff，否则为前一日 23:59）
   */
  function getBookingCutoffForVisitDate(venue, visitDateStr) {
    const rule = venue.rule || {};
    const vp = parseDateStr(visitDateStr);
    if (!vp) return null;

    if (rule.allowSameDay) {
      const { hour, minute } = parseTimeStr(rule.sameDayCutoff || '16:00');
      return beijingToMs(vp.year, vp.month, vp.day, hour, minute, 59);
    }
    const minAdvance = Number(rule.minAdvanceDays || 1);
    const lastBookDayStr = addDays(visitDateStr, -minAdvance);
    const lp = parseDateStr(lastBookDayStr);
    return beijingToMs(lp.year, lp.month, lp.day, 23, 59, 59);
  }

  /**
   * 格式化倒计时文本
   */
  function formatCountdown(targetMs, nowMs) {
    const diff = targetMs - nowMs;
    if (diff <= 0) return '已开放';
    const totalSeconds = Math.floor(diff / 1000);
    const days = Math.floor(totalSeconds / 86400);
    const hours = Math.floor((totalSeconds % 86400) / 3600);
    const minutes = Math.floor((totalSeconds % 3600) / 60);
    const seconds = totalSeconds % 60;

    if (days >= 2) {
      return `${days} 天 ${hours} 小时后`;
    }
    if (days === 1) {
      return `1 天 ${hours} 小时 ${minutes} 分后`;
    }
    if (hours > 0) {
      return `${hours} 小时 ${pad2(minutes)} 分后`;
    }
    if (minutes > 0) {
      return `${minutes} 分 ${pad2(seconds)} 秒后`;
    }
    return `${seconds} 秒后`;
  }

  /**
   * 友好描述开抢日期相对今天的关系
   */
  function formatRelativeOpenTime(openMs, nowMs) {
    const todayStr = formatBeijingDate(nowMs);
    const openDateStr = formatBeijingDate(openMs);
    const p = getBeijingParts(openMs);
    const timePart = `${pad2(p.hour)}:${pad2(p.minute)}`;
    const delta = diffDays(openDateStr, todayStr);

    if (delta === 0) return `今天 ${timePart}`;
    if (delta === 1) return `明天 ${timePart}`;
    if (delta === 2) return `后天 ${timePart}`;
    return `${p.year}-${pad2(p.month)}-${pad2(p.day)} ${timePart}`;
  }

  /**
   * 视图 1：给定当前时间，计算场馆「今天能约哪些日期」与「下一次放票时间」
   */
  function computeTodaySummary(venue, nowDate, holidayOverrides) {
    const nowMs = nowDate instanceof Date ? nowDate.getTime() : Number(nowDate);
    const todayStr = formatBeijingDate(nowMs);
    const rule = venue.rule || {};
    const lookaheadDays = rule.type === 'weekly_batch'
      ? 28
      : Number(rule.advanceDays != null ? rule.advanceDays : 7) + 14;

    const bookableDates = [];
    const closedInRange = [];
    let nextRelease = null;

    for (let offset = 0; offset <= lookaheadDays; offset++) {
      const visitDate = addDays(todayStr, offset);
      const closure = getDateClosureInfo(venue, visitDate, holidayOverrides);
      const openMs = getOpenTimestampForVisitDate(venue, visitDate);
      const cutoffMs = getBookingCutoffForVisitDate(venue, visitDate);

      if (closure.closed) {
        if (openMs <= nowMs && nowMs <= cutoffMs) {
          closedInRange.push(visitDate);
        }
        continue;
      }

      if (openMs <= nowMs && nowMs <= cutoffMs) {
        bookableDates.push(visitDate);
      } else if (openMs > nowMs && !nextRelease) {
        nextRelease = {
          visitDate,
          openMs,
          openDateTimeStr: formatBeijingDateTime(openMs),
          relativeOpenStr: formatRelativeOpenTime(openMs, nowMs),
          countdownStr: formatCountdown(openMs, nowMs),
          isToday: formatBeijingDate(openMs) === todayStr,
          holidayNote: closure.overridden ? closure.reason : ''
        };
      }
    }

    let rangeText = '当前暂无可约日期';
    if (bookableDates.length === 1) {
      rangeText = formatDateWithWeekday(bookableDates[0]);
    } else if (bookableDates.length > 1) {
      const first = formatShortDate(bookableDates[0]);
      const last = formatShortDate(bookableDates[bookableDates.length - 1]);
      rangeText = `${first} ~ ${last}（共 ${bookableDates.length} 天）`;
    }

    const closedHint =
      closedInRange.length > 0
        ? `不含闭馆日 ${closedInRange.map(formatShortDate).join('、')}`
        : '';

    return {
      todayStr,
      bookableDates,
      closedInRange,
      rangeText,
      closedHint,
      nextRelease
    };
  }

  /**
   * 视图 2：给定用户选择的目标参观日，反推该场馆状态与精确开抢时间
   */
  function computeTargetDateStatus(venue, visitDateStr, nowDate, holidayOverrides) {
    const nowMs = nowDate instanceof Date ? nowDate.getTime() : Number(nowDate);
    const todayStr = formatBeijingDate(nowMs);
    const parsed = parseDateStr(visitDateStr);

    if (!parsed) {
      return {
        status: 'invalid',
        statusLabel: '日期无效',
        visitDate: visitDateStr
      };
    }

    if (diffDays(visitDateStr, todayStr) < 0) {
      return {
        status: 'past',
        statusLabel: '日期已过',
        visitDate: visitDateStr,
        detailText: '所选参观日期早于今天'
      };
    }

    const closure = getDateClosureInfo(venue, visitDateStr, holidayOverrides);
    if (closure.closed) {
      return {
        status: 'closed',
        statusLabel: '当日闭馆',
        visitDate: visitDateStr,
        holidayName: closure.holidayName,
        detailText: closure.reason
      };
    }

    const openMs = getOpenTimestampForVisitDate(venue, visitDateStr);
    const cutoffMs = getBookingCutoffForVisitDate(venue, visitDateStr);

    if (nowMs > cutoffMs) {
      return {
        status: 'expired',
        statusLabel: '已截止预约',
        visitDate: visitDateStr,
        openMs,
        openDateTimeStr: formatBeijingDateTime(openMs),
        holidayName: closure.holidayName,
        detailText: venue.rule && venue.rule.allowSameDay
          ? `当日预约已过 ${venue.rule.sameDayCutoff || '16:00'} 截止时间`
          : '该场馆不支持当日预约，需至少提前 1 天预订'
      };
    }

    const overrideNote = closure.overridden && closure.reason ? `（${closure.reason}）` : '';

    if (nowMs >= openMs) {
      return {
        status: 'open',
        statusLabel: '已开放预约',
        visitDate: visitDateStr,
        openMs,
        openDateTimeStr: formatBeijingDateTime(openMs),
        holidayName: closure.holidayName,
        overrideNote: closure.overridden ? closure.reason : '',
        detailText: `已于 ${formatBeijingDateTime(openMs)} 开放，可立即前往官方渠道预约${overrideNote}`
      };
    }

    return {
      status: 'upcoming',
      statusLabel: '尚未开放',
      visitDate: visitDateStr,
      openMs,
      openDateTimeStr: formatBeijingDateTime(openMs),
      relativeOpenStr: formatRelativeOpenTime(openMs, nowMs),
      countdownStr: formatCountdown(openMs, nowMs),
      holidayName: closure.holidayName,
      overrideNote: closure.overridden ? closure.reason : '',
      detailText: `将于 ${formatBeijingDateTime(openMs)} 开始预约${overrideNote}`
    };
  }

  /**
   * 为用户自定义场馆自动生成一句话规则摘要
   */
  function buildRuleSummary(rule) {
    if (!rule) return '';
    const closed = Array.isArray(rule.closedWeekdays) ? rule.closedWeekdays : [];
    const closedText =
      closed.length > 0
        ? `，${closed.map((d) => WEEKDAY_NAMES[d]).join('、')}闭馆${rule.openOnHolidays !== false ? '（法定节假日除外）' : ''}`
        : '，全年开放';

    if (rule.type === 'weekly_batch') {
      const weeks = Number(rule.weeksAhead || 1);
      const wd = WEEKDAY_NAMES[Number(rule.openWeekday != null ? rule.openWeekday : 1)];
      return `提前 ${weeks} 周，每${wd} ${rule.openTime || '00:00'} 集中放票${closedText}`;
    }

    const days = Number(rule.advanceDays != null ? rule.advanceDays : 7);
    return `提前 ${days} 天 ${rule.openTime || '00:00'} 放票${closedText}`;
  }

  const exported = {
    BEIJING_OFFSET_MS,
    WEEKDAY_NAMES,
    getBeijingParts,
    beijingToMs,
    parseDateStr,
    parseTimeStr,
    formatDateStr,
    formatShortDate,
    formatDateWithWeekday,
    formatFullDateWithWeekday,
    formatBeijingDateTime,
    formatBeijingDate,
    addDays,
    diffDays,
    getHolidayInfo,
    getDateClosureInfo,
    isClosedDate,
    getOpenTimestampForVisitDate,
    getBookingCutoffForVisitDate,
    formatCountdown,
    formatRelativeOpenTime,
    computeTodaySummary,
    computeTargetDateStatus,
    buildRuleSummary
  };

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = exported;
  } else {
    root.BookingCalculator = exported;
  }
})(typeof window !== 'undefined' ? window : globalThis);
