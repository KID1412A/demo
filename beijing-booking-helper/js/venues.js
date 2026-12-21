(function (root) {
  'use strict';

  /**
   * 常规公历法定节假日（按 MM-DD 匹配，用于“法定节假日周一不闭馆”默认判断）
   * 说明：仅内置每年固定的公历法定节假日核心日期；农历节假日（春节/清明/端午/中秋）
   * 与国务院当年具体调休安排可通过 SPECIFIC_HOLIDAY_DATES 或单场馆 openOverrides/closedOverrides 补充。
   */
  const RECURRING_HOLIDAYS = {
    '01-01': '元旦',
    '05-01': '劳动节',
    '05-02': '劳动节假期',
    '05-03': '劳动节假期',
    '10-01': '国庆节',
    '10-02': '国庆假期',
    '10-03': '国庆假期',
    '10-04': '国庆假期',
    '10-05': '国庆假期',
    '10-06': '国庆假期',
    '10-07': '国庆假期'
  };

  /**
   * 按完整日期（YYYY-MM-DD）配置的节假日/调休覆盖表（可随当年国务院通知补充）
   * 值格式：{ name: '春节假期', isHoliday: true }
   */
  const SPECIFIC_HOLIDAY_DATES = {};

  /**
   * 北京热门需预约场馆初始配置
   * 说明：
   * - 默认 verificationStatus 为 'unverified'（待核验），不再预设虚假核验日期；
   * - 仅对已实测可达的官网填入 sourceUrl，其余留空（无法自动获取时提示手动添加/编辑）；
   * - 当连接本地服务端后，通过官方抓取同步成功才会更新为 'verified' 并记录真实同步日期。
   */
  const BUILTIN_VENUES = [
    {
      id: 'palace-museum',
      name: '故宫博物院',
      category: 'museum',
      district: '东城区',
      channel: '微信小程序「故宫博物院」',
      sourceUrl: 'https://www.dpm.org.cn/singles_detail/259831.html',
      rule: {
        type: 'rolling_days',
        advanceDays: 7,
        openTime: '20:00',
        allowSameDay: false,
        closedWeekdays: [1],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 7 天 20:00 放票，周一闭馆（法定节假日除外）',
      tips: '不含当日票，需提前实名购票；珍宝馆/钟表馆可同单加购。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'national-museum',
      name: '中国国家博物馆',
      category: 'museum',
      district: '东城区',
      channel: '微信小程序「国家博物馆」',
      sourceUrl: 'https://www.chnmuseum.cn/gbgg/202507/t20250725_272247.shtml',
      rule: {
        type: 'rolling_days',
        advanceDays: 7,
        openTime: '17:00',
        allowSameDay: false,
        closedWeekdays: [1],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 7 天 17:00 放票，周一闭馆（法定节假日除外）',
      tips: '免费需预约，分上午/下午时段；退票通常随时回流票池。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'tiananmen-square',
      name: '天安门广场',
      category: 'attraction',
      district: '东城区',
      channel: '微信小程序「天安门广场预约参观」',
      sourceUrl: '',
      rule: {
        type: 'rolling_days',
        advanceDays: 9,
        openTime: '12:00',
        allowSameDay: false,
        minAdvanceDays: 1,
        closedWeekdays: [],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 1~9 天预约，每日 12:00 放出第 9 天名额',
      tips: '看升旗需选「升旗」时段，至少提前 1 天预约；已约故宫/国博/纪念堂当日可免单独约广场。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'chairman-mao-memorial',
      name: '毛主席纪念堂',
      category: 'attraction',
      district: '东城区',
      channel: '微信小程序「毛主席纪念堂」',
      sourceUrl: '',
      rule: {
        type: 'rolling_days',
        advanceDays: 6,
        openTime: '12:30',
        allowSameDay: false,
        closedWeekdays: [1],
        openOnHolidays: false,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 6 天 12:30 放票，周一闭馆（法定节假日等以公告为准）',
      tips: '免费实名预约，开放时间多为上午，参观需存包。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'prince-gong-mansion',
      name: '恭王府博物馆',
      category: 'museum',
      district: '西城区',
      channel: '微信小程序「恭王府博物馆」',
      sourceUrl: 'https://www.pgm.org.cn/pgm/pwfw/202307/3cbdbeee2c9d4c6584c6a8afbab7b21a.shtml',
      rule: {
        type: 'rolling_days',
        advanceDays: 10,
        openTime: '20:00',
        allowSameDay: true,
        sameDayCutoff: '16:00',
        closedWeekdays: [1],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 10 天 20:00 放票，周一闭馆（法定节假日除外）',
      tips: '旺季票源紧张，建议放票当晚 20:00 准时抢。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'summer-palace',
      name: '颐和园',
      category: 'park',
      district: '海淀区',
      channel: '微信小程序「颐和园」/「畅游公园」',
      sourceUrl: '',
      rule: {
        type: 'rolling_days',
        advanceDays: 7,
        openTime: '00:00',
        allowSameDay: true,
        sameDayCutoff: '17:30',
        closedWeekdays: [],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 7 天 00:00 开放购票，全年开放（园中园周一闭馆）',
      tips: '大门票票量较充足，联票含佛香阁/德和园/苏州街（园中园逢周一关闭）。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'temple-of-heaven',
      name: '天坛公园',
      category: 'park',
      district: '东城区',
      channel: '微信小程序「天坛」/「畅游公园」',
      sourceUrl: '',
      rule: {
        type: 'rolling_days',
        advanceDays: 7,
        openTime: '00:00',
        allowSameDay: true,
        sameDayCutoff: '17:00',
        closedWeekdays: [],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 7 天 00:00 开放购票（祈年殿等园中园周一闭馆）',
      tips: '想进祈年殿、回音壁需买联票；周一仅开放大门票区域。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'military-museum',
      name: '中国人民革命军事博物馆',
      category: 'museum',
      district: '海淀区',
      channel: '微信公众号「中国人民革命军事博物馆」',
      sourceUrl: '',
      rule: {
        type: 'rolling_days',
        advanceDays: 8,
        openTime: '08:00',
        allowSameDay: false,
        closedWeekdays: [1],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 8 天分批放票（08:00 / 17:00 / 20:00），周一闭馆（法定节假日除外）',
      tips: '每日 08:00 首发，17:00 与 20:00 还有补充放票，没抢到可蹲后两轮。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'china-science-museum',
      name: '中国科学技术馆',
      category: 'museum',
      district: '朝阳区',
      channel: '微信小程序「中国科学技术馆」',
      sourceUrl: 'https://cstm.org.cn/',
      rule: {
        type: 'rolling_days',
        advanceDays: 7,
        openTime: '18:00',
        allowSameDay: true,
        sameDayCutoff: '15:30',
        closedWeekdays: [1],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 7 天 18:00 放票，周一闭馆（法定节假日除外）',
      tips: '主展厅与儿童科学乐园、特效影院分别购票，周末儿童乐园非常抢手。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'natural-history-museum',
      name: '国家自然博物馆',
      category: 'museum',
      district: '东城区',
      channel: '微信公众号/小程序「国家自然博物馆」',
      sourceUrl: 'https://www.nnhm.org.cn/cgzx/cgxx/index.shtml',
      rule: {
        type: 'rolling_days',
        advanceDays: 3,
        openTime: '11:00',
        allowSameDay: false,
        closedWeekdays: [1],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 3 天 11:00 放票，周一闭馆（法定节假日除外）',
      tips: '免费需预约，带娃热门馆，建议 11:00 前填好参观人信息。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'yonghe-temple',
      name: '雍和宫',
      category: 'attraction',
      district: '东城区',
      channel: '微信公众号「雍和宫游客信众服务」',
      sourceUrl: '',
      rule: {
        type: 'rolling_days',
        advanceDays: 10,
        openTime: '00:00',
        allowSameDay: true,
        sameDayCutoff: '16:00',
        closedWeekdays: [],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 10 天开放购票（初一/十五及节假日建议卡点）',
      tips: '每日限流分上下午入园；特殊宗教活动日开放时间可能调整。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'capital-museum',
      name: '首都博物馆',
      category: 'museum',
      district: '西城区',
      channel: '微信公众号「首都博物馆」',
      sourceUrl: 'https://www.capitalmuseum.org.cn/visit',
      rule: {
        type: 'rolling_days',
        advanceDays: 7,
        openTime: '00:00',
        allowSameDay: true,
        sameDayCutoff: '16:00',
        closedWeekdays: [2],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 7 天 00:00 开放预约，周二闭馆（法定节假日除外）',
      tips: '免费实名预约，特展可能需要单独预约或购票。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'beijing-planetarium',
      name: '北京天文馆',
      category: 'museum',
      district: '西城区',
      channel: '微信公众号「北京天文馆」',
      sourceUrl: 'https://www.bjp.org.cn/cgzn/pwxx/index.shtml',
      rule: {
        type: 'rolling_days',
        advanceDays: 3,
        openTime: '00:00',
        allowSameDay: true,
        sameDayCutoff: '15:30',
        closedWeekdays: [1, 2],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 3 天 00:00 开放购票，周一、周二闭馆（法定节假日除外）',
      tips: '剧场票含展厅参观，球幕/天象厅热门场次建议零点抢。',
      verificationStatus: 'unverified',
      lastVerified: ''
    },
    {
      id: 'badaling-great-wall',
      name: '八达岭长城',
      category: 'attraction',
      district: '延庆区',
      channel: '微信小程序「长城内外旅游」',
      sourceUrl: '',
      rule: {
        type: 'rolling_days',
        advanceDays: 10,
        openTime: '20:00',
        allowSameDay: true,
        sameDayCutoff: '15:30',
        closedWeekdays: [],
        openOnHolidays: true,
        openOverrides: [],
        closedOverrides: []
      },
      ruleSummary: '提前 10 天 20:00 放票，全年开放',
      tips: '若乘市郊 S2 线或高铁，车票与长城门票建议同步规划。',
      verificationStatus: 'unverified',
      lastVerified: ''
    }
  ];

  const CATEGORY_META = {
    all: { label: '全部' },
    museum: { label: '博物馆' },
    park: { label: '公园' },
    attraction: { label: '景点' }
  };

  const exported = {
    BUILTIN_VENUES,
    CATEGORY_META,
    RECURRING_HOLIDAYS,
    SPECIFIC_HOLIDAY_DATES
  };

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = exported;
  } else {
    root.BookingVenues = exported;
  }
})(typeof window !== 'undefined' ? window : globalThis);
