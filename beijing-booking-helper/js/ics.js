(function (root) {
  'use strict';

  function pad2(num) {
    return String(num).padStart(2, '0');
  }

  /**
   * 转为 RFC 5545 UTC 时间格式: YYYYMMDDTHHMMSSZ
   */
  function formatUtcTimestamp(ms) {
    const d = new Date(ms);
    return (
      d.getUTCFullYear() +
      pad2(d.getUTCMonth() + 1) +
      pad2(d.getUTCDate()) +
      'T' +
      pad2(d.getUTCHours()) +
      pad2(d.getUTCMinutes()) +
      pad2(d.getUTCSeconds()) +
      'Z'
    );
  }

  /**
   * 转义 ICS 文本字段
   */
  function escapeIcsText(text) {
    return String(text || '')
      .replace(/\\/g, '\\\\')
      .replace(/\r\n/g, '\\n')
      .replace(/\n/g, '\\n')
      .replace(/;/g, '\\;')
      .replace(/,/g, '\\,');
  }

  /**
   * 构建单个 VEVENT 块
   * item: { venueId, venueName, visitDate, openMs, openDateTimeStr, channel, tips }
   * leadMinutes: 0 | 5 | 10 | 15 | 30
   */
  function buildEventBlock(item, leadMinutes, nowMs) {
    const lead = Math.max(0, Number(leadMinutes || 0));
    const dtStamp = formatUtcTimestamp(nowMs || Date.now());
    const dtStart = formatUtcTimestamp(item.openMs);
    // 预约提醒日程默认占位 15 分钟
    const dtEnd = formatUtcTimestamp(item.openMs + 15 * 60 * 1000);
    const uid = `${item.venueId}-${item.visitDate}-${item.openMs}@beijing-booking-helper`;

    const summary = `[预约放票] ${item.venueName}（约 ${item.visitDate}）`;
    const leadText = lead === 0 ? '准点提醒' : `提前 ${lead} 分钟提醒`;
    const descLines = [
      `场馆：${item.venueName}`,
      `目标参观日：${item.visitDate}`,
      `放票时间：${item.openDateTimeStr}（北京时间）`,
      `官方预约渠道：${item.channel || '请以官方渠道为准'}`,
      `提醒设置：${leadText}`
    ];
    if (item.tips) {
      descLines.push(`提示：${item.tips}`);
    }

    const alarmSummary = `${item.venueName}（${item.visitDate}）即将开放预约`;

    const lines = [
      'BEGIN:VEVENT',
      `UID:${uid}`,
      `DTSTAMP:${dtStamp}`,
      `DTSTART:${dtStart}`,
      `DTEND:${dtEnd}`,
      `SUMMARY:${escapeIcsText(summary)}`,
      `DESCRIPTION:${escapeIcsText(descLines.join('\n'))}`,
      `LOCATION:${escapeIcsText(item.channel || item.venueName)}`,
      'STATUS:CONFIRMED',
      'BEGIN:VALARM',
      'ACTION:DISPLAY',
      `DESCRIPTION:${escapeIcsText(alarmSummary)}`,
      `TRIGGER:-PT${lead}M`,
      'END:VALARM',
      'END:VEVENT'
    ];

    return lines.join('\r\n');
  }

  /**
   * 生成完整 .ics 文件内容（支持单条或批量）
   */
  function generateIcsContent(items, leadMinutes, nowMs) {
    const validItems = (items || []).filter((item) => item && typeof item.openMs === 'number');
    if (validItems.length === 0) {
      return '';
    }

    const header = [
      'BEGIN:VCALENDAR',
      'VERSION:2.0',
      'PRODID:-//Beijing Booking Helper//CN',
      'CALSCALE:GREGORIAN',
      'METHOD:PUBLISH',
      'X-WR-CALNAME:北京场馆预约提醒',
      'X-WR-TIMEZONE:Asia/Shanghai'
    ].join('\r\n');

    const events = validItems
      .map((item) => buildEventBlock(item, leadMinutes, nowMs))
      .join('\r\n');

    return `${header}\r\n${events}\r\nEND:VCALENDAR\r\n`;
  }

  /**
   * 触发浏览器下载 .ics 文件
   */
  function downloadIcsFile(content, filename) {
    if (!content || typeof document === 'undefined') return false;
    const blob = new Blob([content], { type: 'text/calendar;charset=utf-8' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.download = filename || 'beijing-booking-reminder.ics';
    document.body.appendChild(link);
    link.click();
    document.body.removeChild(link);
    setTimeout(() => URL.revokeObjectURL(url), 1500);
    return true;
  }

  const exported = {
    formatUtcTimestamp,
    escapeIcsText,
    generateIcsContent,
    downloadIcsFile
  };

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = exported;
  } else {
    root.BookingIcs = exported;
  }
})(typeof window !== 'undefined' ? window : globalThis);
