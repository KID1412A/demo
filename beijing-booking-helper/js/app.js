(function () {
  'use strict';

  const { BUILTIN_VENUES, CATEGORY_META } = window.BookingVenues;
  const Calc = window.BookingCalculator;
  const Storage = window.BookingStorage;

  const state = {
    mode: 'today', // 'today' | 'target'
    targetDate: '',
    category: 'all', // 'all' | 'favorites' | 'museum' | 'park' | 'attraction'
    query: '',
    favorites: new Set(Storage.getFavorites()),
    serverConnected: false,
    serverVenues: null,
    syncing: false,
    lastDiscoverVerified: false
  };

  const els = {
    clock: document.getElementById('beijing-clock'),
    tabToday: document.getElementById('tab-today'),
    tabTarget: document.getElementById('tab-target'),
    targetPanel: document.getElementById('target-date-panel'),
    targetDateInput: document.getElementById('target-date-input'),
    quickDates: document.getElementById('quick-dates'),
    searchInput: document.getElementById('search-input'),
    searchClear: document.getElementById('search-clear'),
    filterChips: document.getElementById('filter-chips'),
    summaryBar: document.getElementById('summary-bar'),
    venueList: document.getElementById('venue-list'),
    toast: document.getElementById('toast'),
    btnAddVenue: document.getElementById('btn-add-venue'),
    venueModal: document.getElementById('venue-modal'),
    venueModalTitle: document.getElementById('venue-modal-title'),
    venueModalClose: document.getElementById('venue-modal-close'),
    venueForm: document.getElementById('venue-form'),
    venueEditId: document.getElementById('venue-edit-id'),
    venueName: document.getElementById('venue-name'),
    venueCategory: document.getElementById('venue-category'),
    venueDistrict: document.getElementById('venue-district'),
    venueChannel: document.getElementById('venue-channel'),
    venueRuleType: document.getElementById('venue-rule-type'),
    advanceDaysField: document.getElementById('advance-days-field'),
    venueAdvanceDays: document.getElementById('venue-advance-days'),
    weeksAheadField: document.getElementById('weeks-ahead-field'),
    venueWeeksAhead: document.getElementById('venue-weeks-ahead'),
    openWeekdayField: document.getElementById('open-weekday-field'),
    venueOpenWeekday: document.getElementById('venue-open-weekday'),
    venueOpenTime: document.getElementById('venue-open-time'),
    venueOpenOnHolidays: document.getElementById('venue-open-on-holidays'),
    venueAllowSameDay: document.getElementById('venue-allow-same-day'),
    sameDayCutoffField: document.getElementById('same-day-cutoff-field'),
    venueSameDayCutoff: document.getElementById('venue-same-day-cutoff'),
    venueOpenOverrides: document.getElementById('venue-open-overrides'),
    venueClosedOverrides: document.getElementById('venue-closed-overrides'),
    venueTips: document.getElementById('venue-tips'),
    venueFormError: document.getElementById('venue-form-error'),
    venueDeleteBtn: document.getElementById('venue-delete-btn'),
    venueFormCancel: document.getElementById('venue-form-cancel'),
    btnSyncManual: document.getElementById('btn-sync-manual'),
    syncStatusBar: document.getElementById('sync-status-bar'),
    venueSourceUrl: document.getElementById('venue-source-url'),
    btnDiscoverVenue: document.getElementById('btn-discover-venue'),
    discoverFeedback: document.getElementById('discover-feedback')
  };

  let toastTimer = null;

  function escapeHtml(str) {
    return String(str || '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function showToast(msg) {
    els.toast.textContent = msg;
    els.toast.hidden = false;
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      els.toast.hidden = true;
    }, 2600);
  }

  function getVenues() {
    if (state.serverConnected && Array.isArray(state.serverVenues)) {
      return state.serverVenues;
    }
    return Storage.getAllVenues(BUILTIN_VENUES);
  }

  function setSyncStatus(text, tone) {
    if (!els.syncStatusBar) return;
    if (!text) {
      els.syncStatusBar.hidden = true;
      els.syncStatusBar.textContent = '';
      els.syncStatusBar.className = 'sync-status-bar';
      return;
    }
    els.syncStatusBar.hidden = false;
    els.syncStatusBar.textContent = text;
    els.syncStatusBar.className = 'sync-status-bar' + (tone ? ` sync-status-bar--${tone}` : '');
  }

  function setDiscoverFeedback(text, tone) {
    if (!els.discoverFeedback) return;
    if (!text) {
      els.discoverFeedback.hidden = true;
      els.discoverFeedback.textContent = '';
      els.discoverFeedback.className = 'discover-feedback';
      return;
    }
    els.discoverFeedback.hidden = false;
    els.discoverFeedback.textContent = text;
    els.discoverFeedback.className = 'discover-feedback' + (tone ? ` discover-feedback--${tone}` : '');
  }

  async function apiRequest(path, options) {
    const res = await fetch(path, Object.assign({
      headers: { 'content-type': 'application/json' }
    }, options || {}));
    let data = null;
    try {
      data = await res.json();
    } catch (_e) {
      data = {};
    }
    return { status: res.status, ok: res.ok, data };
  }

  function formatVerificationMeta(venue) {
    const status = venue.verificationStatus || (venue.isCustom ? 'manual' : 'unverified');
    if (status === 'verified') {
      return {
        badgeClass: 'verify-badge verify-badge--verified',
        badgeText: '已核验',
        footerText: venue.lastVerified ? `已核验 · ${venue.lastVerified}` : '已核验'
      };
    }
    if (status === 'manual') {
      return {
        badgeClass: 'verify-badge verify-badge--manual',
        badgeText: '手动录入',
        footerText: venue.lastVerified ? `手动更新 · ${venue.lastVerified}` : '手动维护'
      };
    }
    return {
      badgeClass: 'verify-badge verify-badge--unverified',
      badgeText: '规则待核验',
      footerText: '规则待核验（请以官方渠道为准）'
    };
  }

  function getDefaultTargetDate(now) {
    const todayStr = Calc.formatBeijingDate(now.getTime());
    return Calc.addDays(todayStr, 10);
  }

  function buildQuickDateOptions(now) {
    const todayStr = Calc.formatBeijingDate(now.getTime());
    const p = Calc.parseDateStr(todayStr);
    // 找最近的周六
    const daysToSat = (6 - p.weekday + 7) % 7 || 7;
    const nextSat = Calc.addDays(todayStr, daysToSat);
    const nextNextSat = Calc.addDays(nextSat, 7);

    return [
      { label: '明天', date: Calc.addDays(todayStr, 1) },
      { label: '下个周六', date: nextSat },
      { label: '下下周六', date: nextNextSat },
      { label: '15 天后', date: Calc.addDays(todayStr, 15) },
      { label: '30 天后', date: Calc.addDays(todayStr, 30) }
    ];
  }

  function renderQuickDates(now) {
    const options = buildQuickDateOptions(now);
    els.quickDates.innerHTML = options
      .map((opt) => {
        const active = opt.date === state.targetDate ? ' is-active' : '';
        return `<button type="button" class="quick-date-btn${active}" data-date="${opt.date}">${opt.label} (${Calc.formatShortDate(opt.date)})</button>`;
      })
      .join('');
  }

  function renderFilterChips(allVenues) {
    const counts = {
      all: allVenues.length,
      favorites: allVenues.filter((v) => state.favorites.has(v.id)).length,
      museum: allVenues.filter((v) => v.category === 'museum').length,
      park: allVenues.filter((v) => v.category === 'park').length,
      attraction: allVenues.filter((v) => v.category === 'attraction').length
    };

    const items = [
      { key: 'all', label: '全部' },
      { key: 'favorites', label: '收藏' },
      { key: 'museum', label: '博物馆' },
      { key: 'park', label: '公园' },
      { key: 'attraction', label: '景点' }
    ];

    els.filterChips.innerHTML = items
      .map((item) => {
        const active = state.category === item.key ? ' is-active' : '';
        return `<button type="button" class="chip${active}" data-cat="${item.key}">${item.label}<span class="chip__count">${counts[item.key]}</span></button>`;
      })
      .join('');
  }

  function filterAndSortRows(now) {
    const venues = getVenues();
    const q = state.query.trim().toLowerCase();

    const filtered = venues.filter((v) => {
      if (state.category === 'favorites' && !state.favorites.has(v.id)) return false;
      if (state.category !== 'all' && state.category !== 'favorites' && v.category !== state.category) {
        return false;
      }
      if (q) {
        const hay = `${v.name} ${v.district} ${v.channel} ${v.ruleSummary}`.toLowerCase();
        if (!hay.includes(q)) return false;
      }
      return true;
    });

    const rows = filtered.map((venue) => {
      const isFav = state.favorites.has(venue.id);
      if (state.mode === 'today') {
        const summary = Calc.computeTodaySummary(venue, now);
        return { venue, isFav, summary };
      } else {
        const target = Calc.computeTargetDateStatus(venue, state.targetDate, now);
        return { venue, isFav, target };
      }
    });

    rows.sort((a, b) => {
      if (a.isFav !== b.isFav) return a.isFav ? -1 : 1;
      if (state.mode === 'today') {
        const aMs = a.summary.nextRelease ? a.summary.nextRelease.openMs : Number.MAX_SAFE_INTEGER;
        const bMs = b.summary.nextRelease ? b.summary.nextRelease.openMs : Number.MAX_SAFE_INTEGER;
        return aMs - bMs;
      }
      const order = { upcoming: 0, open: 1, closed: 2, expired: 3, past: 4, invalid: 5 };
      const diff = (order[a.target.status] ?? 9) - (order[b.target.status] ?? 9);
      if (diff !== 0) return diff;
      if (a.target.status === 'upcoming' && b.target.status === 'upcoming') {
        return a.target.openMs - b.target.openMs;
      }
      return 0;
    });

    return { allVenues: venues, rows };
  }

  function starSvg(filled) {
    return filled
      ? '<svg class="icon icon--md" viewBox="0 0 24 24" fill="currentColor" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><polygon points="12 2 15.09 8.26 22 9.27 17 14.14 18.18 21.02 12 17.77 5.82 21.02 7 14.14 2 9.27 8.91 8.26 12 2"/></svg>'
      : '<svg class="icon icon--md" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><polygon points="12 2 15.09 8.26 22 9.27 17 14.14 18.18 21.02 12 17.77 5.82 21.02 7 14.14 2 9.27 8.91 8.26 12 2"/></svg>';
  }

  function renderCard(row) {
    const { venue, isFav } = row;
    const catLabel = (CATEGORY_META[venue.category] && CATEGORY_META[venue.category].label) || venue.category;
    const customBadge = venue.isCustom
      ? '<span class="venue-card__tag custom-badge">自定义</span>'
      : '';

    let bodyHtml = '';
    if (state.mode === 'today') {
      const s = row.summary;
      const next = s.nextRelease;
      bodyHtml = `
        <div class="time-highlight time-highlight--open">
          <div class="time-highlight__label">
            <span>当前可约参观日</span>
            ${s.closedHint ? `<span>${escapeHtml(s.closedHint)}</span>` : ''}
          </div>
          <div class="time-highlight__value">${escapeHtml(s.rangeText)}</div>
        </div>
        ${
          next
            ? `<div class="time-highlight time-highlight--upcoming">
                <div class="time-highlight__label">
                  <span>下一次放票（约 ${escapeHtml(Calc.formatDateWithWeekday(next.visitDate))}）</span>
                  <span class="countdown-badge">${escapeHtml(next.countdownStr)}</span>
                </div>
                <div class="time-highlight__value">${escapeHtml(next.openDateTimeStr)}</div>
                <div class="time-highlight__sub">${escapeHtml(next.relativeOpenStr)} 开放预约</div>
                ${next.holidayNote ? `<div class="time-highlight__sub holiday-note">${escapeHtml(next.holidayNote)}</div>` : ''}
              </div>`
            : ''
        }
      `;
    } else {
      const t = row.target;
      const boxClass =
        t.status === 'upcoming'
          ? 'time-highlight time-highlight--upcoming'
          : t.status === 'open'
            ? 'time-highlight time-highlight--open'
            : 'time-highlight';

      const pillClass = `status-pill status-pill--${t.status}`;
      const mainVal =
        t.status === 'upcoming'
          ? `${t.openDateTimeStr} 开抢`
          : t.status === 'open'
            ? '现在可直接预约'
            : t.statusLabel;

      const subText =
        t.status === 'upcoming'
          ? `${t.relativeOpenStr} 开放（目标参观日：${Calc.formatFullDateWithWeekday(t.visitDate)}）`
          : t.detailText || '';

      bodyHtml = `
        <div class="${boxClass}">
          <div class="time-highlight__label">
            <span class="${pillClass}">${escapeHtml(t.statusLabel)}</span>
            ${t.countdownStr ? `<span class="countdown-badge">${escapeHtml(t.countdownStr)}</span>` : ''}
          </div>
          <div class="time-highlight__value">${escapeHtml(mainVal)}</div>
          <div class="time-highlight__sub">${escapeHtml(subText)}</div>
        </div>
      `;
    }

    const canEdit = Boolean(venue.isCustom || state.serverConnected);
    const manageHtml = canEdit
      ? `<button type="button" class="venue-manage-btn" data-edit-venue="${escapeHtml(venue.id)}">编辑</button>`
      : '';
    const verifyMeta = formatVerificationMeta(venue);
    const sourceHtml = venue.sourceUrl
      ? `<div><strong>官方来源：</strong><a class="source-link" href="${escapeHtml(venue.sourceUrl)}" target="_blank" rel="noopener noreferrer">${escapeHtml(venue.sourceUrl)}</a></div>`
      : '';
    const syncWarnHtml = venue.lastSyncStatus === 'failed'
      ? `<div class="sync-stale-note">上次自动获取失败，以下信息可能已过期（请以官方渠道为准）</div>`
      : '';

    return `
      <article class="venue-card" data-venue-id="${escapeHtml(venue.id)}">
        <div class="venue-card__head">
          <div class="venue-card__title-wrap">
            <div>
              <h2 class="venue-card__name">${escapeHtml(venue.name)}</h2>
              <div class="venue-card__tags">
                <span class="venue-card__tag">${escapeHtml(catLabel)}</span>
                <span class="${verifyMeta.badgeClass}">${escapeHtml(verifyMeta.badgeText)}</span>
                ${customBadge}
                <span>${escapeHtml(venue.district)}</span>
              </div>
            </div>
          </div>
          <button type="button" class="fav-btn${isFav ? ' is-fav' : ''}" data-fav-id="${escapeHtml(venue.id)}" aria-label="${isFav ? '取消收藏' : '收藏'} ${escapeHtml(venue.name)}" aria-pressed="${isFav}">
            ${starSvg(isFav)}
          </button>
        </div>

        <div class="venue-card__body">
          ${bodyHtml}
          <div class="venue-card__meta">
            <div><strong>预约渠道：</strong>${escapeHtml(venue.channel)}</div>
            <div><strong>放票规则：</strong>${escapeHtml(venue.ruleSummary)}</div>
            ${sourceHtml}
            ${venue.tips ? `<div><strong>提示：</strong>${escapeHtml(venue.tips)}</div>` : ''}
            ${syncWarnHtml}
          </div>
        </div>

        <div class="venue-card__footer">
          <span class="venue-card__rule">${escapeHtml(verifyMeta.footerText)}</span>
          ${manageHtml}
        </div>
      </article>
    `;
  }

  function render() {
    const now = new Date();
    const p = Calc.getBeijingParts(now);
    els.clock.textContent = `北京时间 ${String(p.month).padStart(2, '0')}-${String(p.day).padStart(2, '0')} ${String(p.hour).padStart(2, '0')}:${String(p.minute).padStart(2, '0')}`;

    els.tabToday.classList.toggle('is-active', state.mode === 'today');
    els.tabToday.setAttribute('aria-selected', String(state.mode === 'today'));
    els.tabTarget.classList.toggle('is-active', state.mode === 'target');
    els.tabTarget.setAttribute('aria-selected', String(state.mode === 'target'));
    els.targetPanel.hidden = state.mode !== 'target';
    els.searchClear.hidden = !state.query;

    if (state.mode === 'target') {
      els.targetDateInput.value = state.targetDate;
      renderQuickDates(now);
    }

    const { allVenues, rows } = filterAndSortRows(now);
    renderFilterChips(allVenues);

    if (state.mode === 'today') {
      const todayCount = rows.filter((r) => r.summary.nextRelease && r.summary.nextRelease.isToday).length;
      els.summaryBar.innerHTML = `<span>共 ${rows.length} 个场馆${state.favorites.size > 0 ? '（收藏优先展示）' : ''}</span><span>今日待放票 ${todayCount} 个</span>`;
    } else {
      const upcomingCount = rows.filter((r) => r.target.status === 'upcoming').length;
      const openCount = rows.filter((r) => r.target.status === 'open').length;
      els.summaryBar.innerHTML = `<span>目标日 ${escapeHtml(Calc.formatFullDateWithWeekday(state.targetDate))}</span><span>已开放 ${openCount} · 待开抢 ${upcomingCount}</span>`;
    }

    if (rows.length === 0) {
      const isFavEmpty = state.category === 'favorites' && state.favorites.size === 0;
      els.venueList.innerHTML = `
        <div class="empty-state">
          <p class="empty-state__title">${isFavEmpty ? '还没有收藏常用场馆' : '没有找到匹配的场馆'}</p>
          <p class="empty-state__desc">${isFavEmpty ? '点击任意场馆右上角的星标，即可快速收藏并置顶查看。' : '试试换个关键词或切回「全部」分类。'}</p>
          <button type="button" class="btn btn--primary-soft btn--sm" id="btn-reset-filter">查看全部场馆</button>
        </div>
      `;
    } else {
      els.venueList.innerHTML = rows.map(renderCard).join('');
    }
  }

  function bindEvents() {
    els.tabToday.addEventListener('click', () => {
      if (state.mode === 'today') return;
      state.mode = 'today';
      render();
    });

    els.tabTarget.addEventListener('click', () => {
      if (state.mode === 'target') return;
      state.mode = 'target';
      render();
    });

    els.targetDateInput.addEventListener('change', (e) => {
      const val = e.target.value;
      if (Calc.parseDateStr(val)) {
        state.targetDate = val;
        render();
      }
    });

    els.quickDates.addEventListener('click', (e) => {
      const btn = e.target.closest('.quick-date-btn');
      if (!btn) return;
      const d = btn.getAttribute('data-date');
      if (d) {
        state.targetDate = d;
        render();
      }
    });

    els.searchInput.addEventListener('input', (e) => {
      state.query = e.target.value;
      render();
    });

    els.searchClear.addEventListener('click', () => {
      state.query = '';
      els.searchInput.value = '';
      els.searchInput.focus();
      render();
    });

    els.filterChips.addEventListener('click', (e) => {
      const chip = e.target.closest('.chip');
      if (!chip) return;
      state.category = chip.getAttribute('data-cat') || 'all';
      render();
    });

    els.btnAddVenue.addEventListener('click', () => openVenueModal(null));
    els.btnSyncManual.addEventListener('click', handleManualSync);
    els.btnDiscoverVenue.addEventListener('click', handleDiscoverVenue);
    els.venueModalClose.addEventListener('click', closeVenueModal);
    els.venueFormCancel.addEventListener('click', closeVenueModal);
    els.venueModal.addEventListener('click', (e) => {
      if (e.target === els.venueModal) closeVenueModal();
    });
    els.venueRuleType.addEventListener('change', updateVenueFormVisibility);
    els.venueAllowSameDay.addEventListener('change', updateVenueFormVisibility);
    els.venueForm.addEventListener('submit', handleVenueFormSubmit);
    els.venueDeleteBtn.addEventListener('click', handleVenueDelete);

    els.venueList.addEventListener('click', (e) => {
      const resetBtn = e.target.closest('#btn-reset-filter');
      if (resetBtn) {
        state.category = 'all';
        state.query = '';
        els.searchInput.value = '';
        render();
        return;
      }

      const favBtn = e.target.closest('[data-fav-id]');
      if (favBtn) {
        const id = favBtn.getAttribute('data-fav-id');
        const res = Storage.toggleFavorite(id);
        state.favorites = new Set(res.favorites);
        showToast(res.isFavorite ? '已收藏，将优先展示' : '已取消收藏');
        render();
        return;
      }

      const editVenueBtn = e.target.closest('[data-edit-venue]');
      if (editVenueBtn) {
        const id = editVenueBtn.getAttribute('data-edit-venue');
        const venue = getVenues().find((item) => item.id === id && (item.isCustom || state.serverConnected));
        if (venue) openVenueModal(venue);
      }
    });

    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && !els.venueModal.hidden) {
        closeVenueModal();
      }
    });
  }

  function openVenueModal(venue) {
    const isEdit = Boolean(venue);
    const rule = venue && venue.rule ? venue.rule : {};
    state.lastDiscoverVerified = false;

    els.venueForm.reset();
    els.venueEditId.value = isEdit ? venue.id : '';
    els.venueName.value = isEdit ? venue.name : '';
    els.venueCategory.value = isEdit ? venue.category : 'museum';
    els.venueDistrict.value = isEdit ? venue.district || '' : '';
    els.venueChannel.value = isEdit ? venue.channel || '' : '';
    els.venueSourceUrl.value = isEdit ? venue.sourceUrl || '' : '';
    els.venueRuleType.value = rule.type || 'rolling_days';
    els.venueAdvanceDays.value = String(rule.advanceDays != null ? rule.advanceDays : 7);
    els.venueWeeksAhead.value = String(rule.weeksAhead || 1);
    els.venueOpenWeekday.value = String(rule.openWeekday != null ? rule.openWeekday : 1);
    els.venueOpenTime.value = rule.openTime || '20:00';
    els.venueOpenOnHolidays.checked = rule.openOnHolidays !== false;
    els.venueAllowSameDay.checked = Boolean(rule.allowSameDay);
    els.venueSameDayCutoff.value = rule.sameDayCutoff || '16:00';
    els.venueOpenOverrides.value = Array.isArray(rule.openOverrides)
      ? rule.openOverrides.join('\n')
      : '';
    els.venueClosedOverrides.value = Array.isArray(rule.closedOverrides)
      ? rule.closedOverrides.join('\n')
      : '';
    els.venueTips.value = isEdit ? venue.tips || '' : '';

    const closedWeekdays = Array.isArray(rule.closedWeekdays) ? rule.closedWeekdays : [];
    els.venueForm.querySelectorAll('input[name="closed-weekday"]').forEach((checkbox) => {
      checkbox.checked = closedWeekdays.includes(Number(checkbox.value));
    });

    els.venueModalTitle.textContent = isEdit
      ? (venue.isBuiltin ? '编辑场馆信息' : '编辑自定义场馆')
      : '添加自定义场馆';
    els.venueDeleteBtn.hidden = !isEdit || Boolean(venue && venue.isBuiltin);
    setVenueFormError('');
    setDiscoverFeedback('', '');
    updateVenueFormVisibility();
    els.venueModal.hidden = false;
    setTimeout(() => els.venueName.focus(), 0);
  }

  function closeVenueModal() {
    els.venueModal.hidden = true;
    setVenueFormError('');
    setDiscoverFeedback('', '');
  }

  async function handleDiscoverVenue() {
    const name = els.venueName.value.trim();
    const sourceUrl = els.venueSourceUrl.value.trim();
    if (!name) {
      setDiscoverFeedback('请先填写场馆名称，再尝试自动获取。', 'warn');
      els.venueName.focus();
      return;
    }
    if (!state.serverConnected) {
      setDiscoverFeedback(`当前为纯静态模式，未连接本地服务端。当前无法自动获取${name}的预约信息，请手动添加`, 'warn');
      return;
    }

    els.btnDiscoverVenue.disabled = true;
    setDiscoverFeedback('正在抓取官方公开页面，请稍候…', '');
    try {
      const res = await apiRequest('/api/venues/discover', {
        method: 'POST',
        body: JSON.stringify({ name, sourceUrl })
      });
      const data = res.data || {};
      if (data.ok && data.rule) {
        state.lastDiscoverVerified = true;
        els.venueRuleType.value = data.rule.type || 'rolling_days';
        if (data.rule.advanceDays != null) els.venueAdvanceDays.value = String(data.rule.advanceDays);
        if (data.rule.openTime) els.venueOpenTime.value = data.rule.openTime;
        els.venueOpenOnHolidays.checked = data.rule.openOnHolidays !== false;
        els.venueAllowSameDay.checked = Boolean(data.rule.allowSameDay);
        const closed = Array.isArray(data.rule.closedWeekdays) ? data.rule.closedWeekdays : [];
        els.venueForm.querySelectorAll('input[name="closed-weekday"]').forEach((cb) => {
          cb.checked = closed.includes(Number(cb.value));
        });
        updateVenueFormVisibility();
        const excerpt = data.excerpt ? ` 原文摘录：${data.excerpt}` : '';
        setDiscoverFeedback(`${data.message}（${data.ruleSummary}）。${excerpt}`, 'ok');
      } else {
        state.lastDiscoverVerified = false;
        const msg = data.message || `当前无法自动获取${name}的预约信息，请手动添加`;
        setDiscoverFeedback(msg, 'warn');
      }
    } catch (_err) {
      state.lastDiscoverVerified = false;
      setDiscoverFeedback(`当前无法自动获取${name}的预约信息，请手动添加`, 'warn');
    } finally {
      els.btnDiscoverVenue.disabled = false;
    }
  }

  async function handleManualSync() {
    if (!state.serverConnected) {
      setSyncStatus('当前为纯静态模式，请先在本机运行 node server/index.js 并通过 http://127.0.0.1:8787 访问后再同步。', 'warn');
      showToast('未连接本地服务端，无法实时抓取');
      return;
    }
    if (state.syncing) return;

    state.syncing = true;
    els.btnSyncManual.disabled = true;
    setSyncStatus('正在抓取官方公开页面并同步最新预约信息…', '');
    try {
      const res = await apiRequest('/api/sync/manual', {
        method: 'POST',
        body: JSON.stringify({})
      });
      if (res.status === 429) {
        const msg = (res.data && res.data.message) || '请求过于频繁，请一分钟后再试';
        setSyncStatus(msg, 'warn');
        showToast(msg);
        return;
      }
      if (res.ok && res.data) {
        if (Array.isArray(res.data.venues)) {
          state.serverVenues = res.data.venues;
          render();
        }
        const okCount = res.data.summary ? res.data.summary.ok : 0;
        const failCount = res.data.summary ? res.data.summary.failed : 0;
        const tone = failCount > 0 && okCount === 0 ? 'warn' : 'ok';
        setSyncStatus(res.data.message || '同步完成', tone);
        showToast(res.data.message || '同步完成');
      } else {
        const msg = (res.data && res.data.message) || '同步失败，请稍后重试';
        setSyncStatus(msg, 'warn');
        showToast(msg);
      }
    } catch (_err) {
      setSyncStatus('连接本地服务端失败，请确认本地服务正在运行。', 'warn');
      showToast('连接本地服务端失败');
    } finally {
      state.syncing = false;
      els.btnSyncManual.disabled = false;
    }
  }

  function updateVenueFormVisibility() {
    const isWeekly = els.venueRuleType.value === 'weekly_batch';
    els.advanceDaysField.hidden = isWeekly;
    els.weeksAheadField.hidden = !isWeekly;
    els.openWeekdayField.hidden = !isWeekly;
    els.sameDayCutoffField.hidden = !els.venueAllowSameDay.checked;
  }

  function setVenueFormError(message) {
    els.venueFormError.textContent = message || '';
    els.venueFormError.hidden = !message;
  }

  function parseOverrideDates(rawValue, fieldLabel) {
    const dates = String(rawValue || '')
      .split(/[\n,，;；\s]+/)
      .map((item) => item.trim())
      .filter(Boolean);
    const invalid = dates.find((dateStr) => !Calc.parseDateStr(dateStr));
    if (invalid) {
      throw new Error(`${fieldLabel}中的「${invalid}」格式不正确，请使用 YYYY-MM-DD`);
    }
    return Array.from(new Set(dates)).sort();
  }

  function validateTime(value, label) {
    if (!/^(?:[01]\d|2[0-3]):[0-5]\d$/.test(value)) {
      throw new Error(`请填写有效的${label}`);
    }
    return value;
  }

  async function handleVenueFormSubmit(event) {
    event.preventDefault();
    setVenueFormError('');

    try {
      const editingId = els.venueEditId.value;
      const name = els.venueName.value.trim();
      const channel = els.venueChannel.value.trim();
      const sourceUrl = els.venueSourceUrl.value.trim();
      if (!name) throw new Error('请填写场馆名称');
      if (!channel) throw new Error('请填写官方预约渠道');

      const duplicate = getVenues().find((venue) => venue.name === name && venue.id !== editingId);
      if (duplicate) throw new Error('已存在同名场馆，请修改名称或直接编辑原场馆');

      const type = els.venueRuleType.value;
      const rule = {
        type,
        openTime: validateTime(els.venueOpenTime.value, '放票时间'),
        closedWeekdays: Array.from(
          els.venueForm.querySelectorAll('input[name="closed-weekday"]:checked')
        ).map((checkbox) => Number(checkbox.value)),
        openOnHolidays: els.venueOpenOnHolidays.checked,
        allowSameDay: els.venueAllowSameDay.checked,
        openOverrides: parseOverrideDates(els.venueOpenOverrides.value, '临时开放日'),
        closedOverrides: parseOverrideDates(els.venueClosedOverrides.value, '临时闭馆日')
      };

      if (type === 'weekly_batch') {
        const weeksAhead = Number(els.venueWeeksAhead.value);
        if (!Number.isInteger(weeksAhead) || weeksAhead < 1 || weeksAhead > 8) {
          throw new Error('提前周数需为 1~8 的整数');
        }
        rule.weeksAhead = weeksAhead;
        rule.openWeekday = Number(els.venueOpenWeekday.value);
      } else {
        const advanceDays = Number(els.venueAdvanceDays.value);
        if (!Number.isInteger(advanceDays) || advanceDays < 0 || advanceDays > 60) {
          throw new Error('提前天数需为 0~60 的整数');
        }
        rule.advanceDays = advanceDays;
      }

      if (rule.allowSameDay) {
        rule.sameDayCutoff = validateTime(els.venueSameDayCutoff.value, '当天预约截止时间');
      }

      const payload = {
        id: editingId || undefined,
        name,
        category: els.venueCategory.value,
        district: els.venueDistrict.value.trim() || '北京',
        channel,
        sourceUrl,
        rule,
        ruleSummary: Calc.buildRuleSummary(rule),
        tips: els.venueTips.value.trim(),
        verificationStatus: state.lastDiscoverVerified ? 'verified' : 'manual',
        lastVerified: Calc.formatBeijingDate(Date.now())
      };

      let savedName = name;
      let savedId = editingId;
      if (state.serverConnected) {
        const res = await apiRequest('/api/venues', {
          method: 'POST',
          body: JSON.stringify(payload)
        });
        if (!res.ok || !res.data || !res.data.ok) {
          throw new Error((res.data && res.data.message) || '保存到本地服务端失败');
        }
        state.serverVenues = res.data.venues;
        savedName = res.data.venue.name;
        savedId = res.data.venue.id;
      } else {
        const record = Storage.upsertCustomVenue(payload);
        savedName = record.name;
        savedId = record.id;
      }

      state.favorites = new Set(Storage.getFavorites());
      closeVenueModal();
      render();
      showToast(editingId ? `已更新「${savedName}」` : `已添加「${savedName}」`);
    } catch (error) {
      setVenueFormError(error.message || '保存失败，请检查填写内容');
    }
  }

  async function handleVenueDelete() {
    const venueId = els.venueEditId.value;
    const venue = getVenues().find((item) => item.id === venueId && item.isCustom);
    if (!venue) return;
    if (!window.confirm(`确定删除自定义场馆「${venue.name}」吗？此操作只影响本机数据。`)) {
      return;
    }

    if (state.serverConnected) {
      try {
        const res = await apiRequest(`/api/venues/${encodeURIComponent(venueId)}`, {
          method: 'DELETE'
        });
        if (!res.ok || !res.data || !res.data.ok) {
          setVenueFormError((res.data && res.data.message) || '删除失败');
          return;
        }
        state.serverVenues = res.data.venues;
      } catch (_err) {
        setVenueFormError('连接本地服务端失败，无法删除');
        return;
      }
      Storage.removeFavorite(venueId);
    } else {
      Storage.deleteCustomVenue(venueId);
    }

    state.favorites = new Set(Storage.getFavorites());
    closeVenueModal();
    render();
    showToast(`已删除「${venue.name}」`);
  }

  async function connectLocalServerAndDailySync() {
    if (window.location.protocol !== 'http:' && window.location.protocol !== 'https:') {
      return;
    }
    try {
      const health = await apiRequest('/api/health');
      if (!health.ok || !health.data || !health.data.ok) return;
      state.serverConnected = true;

      const listRes = await apiRequest('/api/venues');
      if (listRes.ok && listRes.data && Array.isArray(listRes.data.venues)) {
        state.serverVenues = listRes.data.venues;
        render();
      }

      // 场景(2)：当天首次打开自动触发一次后台同步，不阻塞首屏展示
      const dailyRes = await apiRequest('/api/sync/daily-open', {
        method: 'POST',
        body: JSON.stringify({})
      });
      if (dailyRes.ok && dailyRes.data) {
        if (Array.isArray(dailyRes.data.venues)) {
          state.serverVenues = dailyRes.data.venues;
          render();
        }
        if (dailyRes.data.triggered && dailyRes.data.summary) {
          const { ok, failed } = dailyRes.data.summary;
          setSyncStatus(
            `今日首次打开已完成自动同步：更新 ${ok} 个，未能自动获取 ${failed} 个。`,
            failed > 0 && ok === 0 ? 'warn' : 'ok'
          );
        }
      }
    } catch (_err) {
      // 纯静态环境（如 GitHub Pages）自动降级，保持静默
      state.serverConnected = false;
    }
  }

  function init() {
    const now = new Date();
    state.targetDate = getDefaultTargetDate(now);
    bindEvents();
    render();
    void connectLocalServerAndDailySync();

    // 每 15 秒刷新一次倒计时与北京时间
    setInterval(render, 15000);
  }

  init();
})();
