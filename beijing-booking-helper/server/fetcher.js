'use strict';

const dns = require('node:dns/promises');
const net = require('node:net');

const DEFAULT_TIMEOUT_MS = 10_000;
const DEFAULT_MAX_BYTES = 1024 * 1024; // 1MB
const MAX_REDIRECTS = 3;

const WEEKDAY_CHAR_MAP = {
  '日': 0,
  '天': 0,
  '一': 1,
  '二': 2,
  '三': 3,
  '四': 4,
  '五': 5,
  '六': 6
};

function buildFallbackMessage(venueName) {
  const safeName = String(venueName || '该场馆').trim() || '该场馆';
  return `当前无法自动获取${safeName}的预约信息，请手动添加`;
}

function isPrivateIp(ip) {
  const family = net.isIP(ip);
  if (family === 4) {
    const parts = ip.split('.').map(Number);
    if (parts[0] === 10) return true;
    if (parts[0] === 127) return true;
    if (parts[0] === 0) return true;
    if (parts[0] === 169 && parts[1] === 254) return true;
    if (parts[0] === 172 && parts[1] >= 16 && parts[1] <= 31) return true;
    if (parts[0] === 192 && parts[1] === 168) return true;
    if (parts[0] === 100 && parts[1] >= 64 && parts[1] <= 127) return true;
    return false;
  }
  if (family === 6) {
    const lower = ip.toLowerCase();
    if (lower === '::1' || lower === '::') return true;
    if (lower.startsWith('fc') || lower.startsWith('fd')) return true;
    if (lower.startsWith('fe80:')) return true;
    if (lower.startsWith('::ffff:')) {
      return isPrivateIp(lower.slice(7));
    }
    return false;
  }
  return true;
}

async function validatePublicUrl(rawUrl, options) {
  const opts = options || {};
  let parsed;
  try {
    parsed = new URL(String(rawUrl || '').trim());
  } catch (_e) {
    return { ok: false, reason: '无效的链接格式' };
  }

  const allowedProtocols = opts.allowHttpForTest ? ['https:', 'http:'] : ['https:'];
  if (!allowedProtocols.includes(parsed.protocol)) {
    return { ok: false, reason: '仅支持 HTTPS 官方公开链接' };
  }

  if (parsed.username || parsed.password) {
    return { ok: false, reason: '链接不允许包含认证信息' };
  }

  const hostname = parsed.hostname.toLowerCase();
  if (!opts.allowLocalForTest) {
    if (
      hostname === 'localhost' ||
      hostname.endsWith('.local') ||
      hostname.endsWith('.internal') ||
      hostname.endsWith('.localhost')
    ) {
      return { ok: false, reason: '不允许访问本机或内网地址' };
    }

    if (net.isIP(hostname)) {
      if (isPrivateIp(hostname)) {
        return { ok: false, reason: '不允许访问私网 IP 地址' };
      }
    } else {
      try {
        const records = await dns.lookup(hostname, { all: true });
        if (!records || records.length === 0) {
          return { ok: false, reason: '域名解析失败' };
        }
        if (records.some((r) => isPrivateIp(r.address))) {
          return { ok: false, reason: '域名指向私网地址，已拦截' };
        }
      } catch (_err) {
        return { ok: false, reason: '域名解析失败' };
      }
    }
  }

  return { ok: true, url: parsed.toString() };
}

function htmlToPlainText(html) {
  return String(html || '')
    .replace(/<script[\s\S]*?<\/script>/gi, ' ')
    .replace(/<style[\s\S]*?<\/style>/gi, ' ')
    .replace(/<noscript[\s\S]*?<\/noscript>/gi, ' ')
    .replace(/<[^>]+>/g, ' ')
    .replace(/&nbsp;/gi, ' ')
    .replace(/&ldquo;|&rdquo;|&quot;/gi, '"')
    .replace(/&lsquo;|&rsquo;/gi, "'")
    .replace(/&mdash;|&ndash;/gi, '—')
    .replace(/&amp;/gi, '&')
    .replace(/&lt;/gi, '<')
    .replace(/&gt;/gi, '>')
    .replace(/\s+/g, ' ')
    .trim();
}

async function readResponseWithLimit(response, maxBytes) {
  const limit = Number(maxBytes) || DEFAULT_MAX_BYTES;
  if (!response.body || typeof response.body.getReader !== 'function') {
    const text = await response.text();
    if (Buffer.byteLength(text, 'utf8') > limit) {
      throw new Error('页面体积超过限制');
    }
    return text;
  }

  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > limit) {
      try { await reader.cancel(); } catch (_e) {}
      throw new Error('页面体积超过限制');
    }
    chunks.push(Buffer.from(value));
  }
  return Buffer.concat(chunks).toString('utf8');
}

async function fetchPublicHtml(rawUrl, options) {
  const opts = options || {};
  const timeoutMs = Number(opts.timeoutMs) || DEFAULT_TIMEOUT_MS;
  const maxBytes = Number(opts.maxBytes) || DEFAULT_MAX_BYTES;
  const fetchImpl = opts.fetchImpl || fetch;

  let currentUrl = rawUrl;
  for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
    const check = await validatePublicUrl(currentUrl, opts);
    if (!check.ok) {
      return { ok: false, reason: check.reason };
    }

    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), timeoutMs);
    try {
      const res = await fetchImpl(check.url, {
        method: 'GET',
        redirect: 'manual',
        signal: ctrl.signal,
        headers: {
          'user-agent':
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
          accept: 'text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.8',
          'accept-language': 'zh-CN,zh;q=0.9'
        }
      });

      if (res.status >= 300 && res.status < 400) {
        const location = res.headers.get('location');
        if (!location) {
          return { ok: false, reason: `重定向缺少目标地址（HTTP ${res.status}）` };
        }
        currentUrl = new URL(location, check.url).toString();
        continue;
      }

      if (res.status < 200 || res.status >= 300) {
        return { ok: false, reason: `官方页面返回 HTTP ${res.status}` };
      }

      const html = await readResponseWithLimit(res, maxBytes);
      return { ok: true, finalUrl: check.url, status: res.status, html };
    } catch (err) {
      const msg = err && err.name === 'AbortError' ? '请求官方页面超时' : (err && err.message) || '网络请求失败';
      return { ok: false, reason: msg };
    } finally {
      clearTimeout(timer);
    }
  }

  return { ok: false, reason: '重定向次数过多' };
}

function normalizeTime(hourStr, minStr) {
  const h = Number(hourStr);
  const m = Number(minStr);
  if (!Number.isInteger(h) || !Number.isInteger(m) || h < 0 || h > 23 || m < 0 || m > 59) {
    return null;
  }
  return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
}

function extractExcerpts(plainText) {
  const keywords = ['开始预约', '开始预订', '放票', '提前', '闭馆', '预约'];
  const snippets = [];
  for (const kw of keywords) {
    const idx = plainText.indexOf(kw);
    if (idx >= 0) {
      const start = Math.max(0, idx - 25);
      const end = Math.min(plainText.length, idx + 70);
      const slice = plainText.slice(start, end).trim();
      if (slice && !snippets.some((s) => s.includes(slice) || slice.includes(s))) {
        snippets.push(slice);
      }
    }
    if (snippets.length >= 3) break;
  }
  return snippets.join(' … ').slice(0, 320);
}

function parseChineseOrArabicNumber(raw) {
  const s = String(raw || '').trim();
  if (/^\d{1,2}$/.test(s)) return Number(s);
  const digits = { '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9 };
  if (s === '十') return 10;
  if (s.length === 1 && digits[s] != null) return digits[s];
  if (s.startsWith('十') && s.length === 2 && digits[s[1]] != null) return 10 + digits[s[1]];
  if (s.endsWith('十') && s.length === 2 && digits[s[0]] != null) return digits[s[0]] * 10;
  if (s.length === 3 && s[1] === '十' && digits[s[0]] != null && digits[s[2]] != null) {
    return digits[s[0]] * 10 + digits[s[2]];
  }
  return null;
}

/**
 * 从官方页面纯文本中保守提取结构化预约规则
 * 只有同时明确识别到 advanceDays 和 openTime 时，才判定为完整解析成功
 */
function parseBookingRuleFromText(plainText) {
  const text = String(plainText || '');
  if (!text) {
    return { complete: false, rule: null, partial: {}, excerpt: '' };
  }

  const numToken = '(\\d{1,2}|[一二两三四五六七八九十]{1,3})';
  let advanceDays = null;
  const advancePatterns = [
    new RegExp(`提前\\s*\\d+\\s*[~～至-]\\s*${numToken}\\s*[天日]`),
    new RegExp(`最早可于参观(?:前)?\\s*${numToken}\\s*[天日](?:前)?`),
    new RegExp(`参观前\\s*${numToken}\\s*[天日]`),
    new RegExp(`参观\\s*${numToken}\\s*[天日]前`),
    new RegExp(`提前\\s*${numToken}\\s*[天日](?:内)?(?:[^。；\\n]{0,30})(?:预约|预订|放票|订票|购票|开放)`),
    new RegExp(`(?:预约|预订|放票|购票)[^。；\\n]{0,12}提前\\s*${numToken}\\s*[天日]`)
  ];
  for (const rx of advancePatterns) {
    const m = rx.exec(text);
    if (m) {
      const num = parseChineseOrArabicNumber(m[1]);
      if (Number.isInteger(num) && num >= 0 && num <= 60) {
        advanceDays = num;
        break;
      }
    }
  }

  let openTime = null;
  const timePatterns = [
    /(?:放票|预约放票|预约开放|预订开放|更新)时间(?:为)?\s*[:：]?\s*(?:每日|每天)?\s*(?<!\d)(\d{1,2})\s*[:：]\s*(\d{2})(?!\s*[-—–~～至])/,
    /(?:每日|每天)\s*(?<!\d)(\d{1,2})\s*[:：]\s*(\d{2})(?!\s*[-—–~～至])\s*(?:更新|放票|开放预约|开始预约|开始预订|准时)/,
    /(?:提前[^。；\n]{0,15}?|参观(?:前)?\s*(?:\d{1,2}|[一二两三四五六七八九十]{1,3})\s*[天日](?:前)?|每日|每天|于[^。；\n]{0,10}?)\s*(?<!\d)(\d{1,2})\s*[:：]\s*(\d{2})(?!\s*[-—–~～至])\s*(?:起|开始)?(?:预约|预订|放票|订票|购票|开放预约|发售|更新)/,
    /(?<!\d)(\d{1,2})\s*[:：]\s*(\d{2})(?!\s*[-—–~～至])\s*(?:开始预约|开始预订|放票|开放预约|准时放票)/
  ];
  for (const rx of timePatterns) {
    const m = rx.exec(text);
    if (m) {
      const t = normalizeTime(m[1], m[2]);
      if (t) {
        openTime = t;
        break;
      }
    }
  }

  const closedSet = new Set();
  const multiClosed = /(?:每周|逢)?(?:周|星期)([一二三四五六日天])[、和及与](?:周|星期)?([一二三四五六日天])(?:为|例行|常规)?(?:全天)?闭馆/g;
  let mm;
  while ((mm = multiClosed.exec(text)) !== null) {
    if (WEEKDAY_CHAR_MAP[mm[1]] != null) closedSet.add(WEEKDAY_CHAR_MAP[mm[1]]);
    if (WEEKDAY_CHAR_MAP[mm[2]] != null) closedSet.add(WEEKDAY_CHAR_MAP[mm[2]]);
  }
  const singleClosed = /(?:每周|逢|实行)?(?:周|星期)([一二三四五六日天])(?:为|例行|常规)?(?:全天)?闭馆/g;
  let sm;
  while ((sm = singleClosed.exec(text)) !== null) {
    if (WEEKDAY_CHAR_MAP[sm[1]] != null) closedSet.add(WEEKDAY_CHAR_MAP[sm[1]]);
  }
  const labelClosed = /闭馆(?:时间|日)\s*[:：]\s*(?:每)?(?:周|星期)([一二三四五六日天])(?:[、和及与](?:周|星期)?([一二三四五六日天]))?/g;
  let lm;
  while ((lm = labelClosed.exec(text)) !== null) {
    if (WEEKDAY_CHAR_MAP[lm[1]] != null) closedSet.add(WEEKDAY_CHAR_MAP[lm[1]]);
    if (lm[2] && WEEKDAY_CHAR_MAP[lm[2]] != null) closedSet.add(WEEKDAY_CHAR_MAP[lm[2]]);
  }

  const closedWeekdays = Array.from(closedSet).sort((a, b) => a - b);
  const openOnHolidays = /法定节假日除外|节假日正常开放|节假日照常开放/.test(text) ? true : true;

  let allowSameDay = false;
  if (/参观当日不|不含当日|不售当日|当日不可预约|至少提前\s*1\s*天/.test(text)) {
    allowSameDay = false;
  } else if (/可预约当日|支持当日预约|当天可预约/.test(text)) {
    allowSameDay = true;
  }

  const excerpt = extractExcerpts(text);
  const partial = {
    advanceDays,
    openTime,
    closedWeekdays,
    openOnHolidays,
    allowSameDay
  };

  if (advanceDays === null || !openTime) {
    return { complete: false, rule: null, partial, excerpt };
  }

  return {
    complete: true,
    rule: {
      type: 'rolling_days',
      advanceDays,
      openTime,
      allowSameDay,
      closedWeekdays,
      openOnHolidays,
      openOverrides: [],
      closedOverrides: []
    },
    partial,
    excerpt
  };
}

/**
 * 统一抓取并解析场馆官方预约信息；任一环节无法可靠完成时返回统一兜底文案
 */
async function fetchAndParseVenue(venueName, sourceUrl, options) {
  const fallbackMessage = buildFallbackMessage(venueName);
  if (!sourceUrl || !String(sourceUrl).trim()) {
    return {
      ok: false,
      message: fallbackMessage,
      reason: '未提供官方公开页面链接',
      excerpt: '',
      rule: null
    };
  }

  const fetched = await fetchPublicHtml(sourceUrl, options);
  if (!fetched.ok) {
    return {
      ok: false,
      message: fallbackMessage,
      reason: fetched.reason,
      excerpt: '',
      rule: null
    };
  }

  const plainText = htmlToPlainText(fetched.html);
  const parsed = parseBookingRuleFromText(plainText);
  if (!parsed.complete) {
    return {
      ok: false,
      message: fallbackMessage,
      reason: '页面未包含完整的提前天数与精确放票时分',
      excerpt: parsed.excerpt,
      partial: parsed.partial,
      finalUrl: fetched.finalUrl,
      rule: null
    };
  }

  return {
    ok: true,
    message: '已自动提取官方预约规则，请核对后保存',
    finalUrl: fetched.finalUrl,
    excerpt: parsed.excerpt,
    rule: parsed.rule
  };
}

module.exports = {
  buildFallbackMessage,
  isPrivateIp,
  validatePublicUrl,
  htmlToPlainText,
  parseBookingRuleFromText,
  fetchPublicHtml,
  fetchAndParseVenue
};
