(function () {
  'use strict';

  const { BUILTIN_VENUES, CATEGORY_META } = window.BookingVenues;
  const Calc = window.BookingCalculator;
  const Ics = window.BookingIcs;
  const Storage = window.BookingStorage;

  const state = {
    mode: 'today', // 'today' | 'target'
    targetDate: '',
    category: 'all', // 'all' | 'favorites' | 'museum' | 'park' | 'attraction'
    query: '',
    favorites: new Set(Storage.getFavorites()),
    leadMinutes: Storage.getLeadMinutes(),
    batchMode: false,
    selectedMap: new Map(), // venueId -> reminderItem
    modalMode: 'settings', // 'settings' | 'single'
    pendingItem: null,
    tempLeadMinutes: Storage.getLeadMinutes()
  };

  const els = {
    wechatBanner: document.getElementById('wechat-banner'),
    wechatBannerClose: document.getElementById('wechat-banner-close'),
    clock: document.getElementById('beijing-clock'),
    leadTimeLabel: document.getElementById('lead-time-label'),
    btnReminderSettings: document.getElementById('btn-reminder-settings'),
    tabToday: document.getElementById('tab-today'),
    tabTarget: document.getElementById('tab-target'),
    targetPanel: document.getElementById('target-date-panel'),
    targetDateInput: document.getElementById('target-date-input'),
    quickDates: document.getElementById('quick-dates'),
    searchInput: document.getElementById('search-input'),
    searchClear: document.getElementById('search-clear'),
    btnBatchMode: document.getElementById('btn-batch-mode'),
    filterChips: document.getElementById('filter-chips'),
    summaryBar: document.getElementById('summary-bar'),
    venueList: document.getElementById('venue-list'),
    batchBar: document.getElementById('batch-bar'),
    batchCount: document.getElementById('batch-count'),
    batchSelectAll: document.getElementById('batch-select-all'),
    batchClear: document.getElementById('batch-clear'),
    batchExportBtn: document.getElementById('batch-export-btn'),
    modal: document.getElementById('reminder-modal'),
    modalTitle: document.getElementById('modal-title'),
    modalPreview: document.getElementById('modal-event-preview'),
    modalClose: document.getElementById('modal-close'),
    modalCancel: document.getElementById('modal-cancel'),
    modalConfirm: document.getElementById('modal-confirm'),
    leadOptions: document.getElementById('lead-options'),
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
    venueFormCancel: document.getElementById('venue-form-cancel')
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

  function formatLeadLabel(minutes) {
    return minutes === 0 ? '准点提醒' : `提前${minutes}分`;
  }

  function getVenues() {
    return Storage.getAllVenues(BUILTIN_VENUES);
  }

  function detectWeChat() {
    const ua = navigator.userAgent || '';
    if (/MicroMessenger/i.test(ua)) {
      els.wechatBanner.hidden = false;
    }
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
        const reminderItem = summary.nextRelease
          ? {
              venueId: venue.id,
              venueName: venue.name,
              visitDate: summary.nextRelease.visitDate,
              openMs: summary.nextRelease.openMs,
              openDateTimeStr: summary.nextRelease.openDateTimeStr,
              channel: venue.channel,
              tips: venue.tips
            }
          : null;
        return { venue, isFav, summary, reminderItem };
      } else {
        const target = Calc.computeTargetDateStatus(venue, state.targetDate, now);
        const reminderItem =
          target.status === 'upcoming'
            ? {
                venueId: venue.id,
                venueName: venue.name,
                visitDate: target.visitDate,
                openMs: target.openMs,
                openDateTimeStr: target.openDateTimeStr,
                channel: venue.channel,
                tips: venue.tips
              }
            : null;
        return { venue, isFav, target, reminderItem };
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

  function bellSvg() {
    return '<svg class="icon icon--xs" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><path d="M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9"/><path d="M13.73 21a2 2 0 0 1-3.46 0"/></svg>';
  }

  function renderCard(row) {
    const { venue, isFav, reminderItem } = row;
    const catLabel = (CATEGORY_META[venue.category] && CATEGORY_META[venue.category].label) || venue.category;
    const canRemind = Boolean(reminderItem);
    const isChecked = state.batchMode && canRemind && state.selectedMap.has(venue.id);
    const customBadge = venue.isCustom
      ? '<span class="venue-card__tag custom-badge">自定义</span>'
      : '';

    const checkboxHtml =
      state.batchMode && canRemind
        ? `<input type="checkbox" class="venue-card__checkbox" data-batch-id="${escapeHtml(venue.id)}" ${isChecked ? 'checked' : ''} aria-label="选择 ${escapeHtml(venue.name)} 导出日历" />`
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

    const actionHtml = state.batchMode
      ? canRemind
        ? `<button type="button" class="btn btn--sm ${isChecked ? 'btn--primary-soft' : 'btn--ghost'}" data-toggle-batch="${escapeHtml(venue.id)}">${isChecked ? '已加入批量' : '加入批量'}</button>`
        : `<span class="venue-card__rule">无需设开抢提醒</span>`
      : canRemind
        ? `<button type="button" class="btn btn--sm btn--accent" data-remind-id="${escapeHtml(venue.id)}">${bellSvg()}<span>设日历提醒</span></button>`
        : `<span class="venue-card__rule">${state.mode === 'target' && row.target.status === 'open' ? '当前已开放' : '暂无待放票'}</span>`;

    const manageHtml = venue.isCustom
      ? `<button type="button" class="venue-manage-btn" data-edit-venue="${escapeHtml(venue.id)}">编辑</button>`
      : '';

    return `
      <article class="venue-card${isChecked ? ' is-selected' : ''}" data-venue-id="${escapeHtml(venue.id)}">
        <div class="venue-card__head">
          <div class="venue-card__title-wrap">
            ${checkboxHtml}
            <div>
              <h2 class="venue-card__name">${escapeHtml(venue.name)}</h2>
              <div class="venue-card__tags">
                <span class="venue-card__tag">${escapeHtml(catLabel)}</span>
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
            ${venue.tips ? `<div><strong>提示：</strong>${escapeHtml(venue.tips)}</div>` : ''}
          </div>
        </div>

        <div class="venue-card__footer">
          <span class="venue-card__rule">${venue.isCustom ? '更新' : '核对'}：${escapeHtml(venue.lastVerified || '-')}</span>
          ${manageHtml}${actionHtml}
        </div>
      </article>
    `;
  }

  let lastRenderedRows = [];

  function syncBatchBar() {
    document.body.classList.toggle('has-batch-bar', state.batchMode);
    els.batchBar.hidden = !state.batchMode;
    els.btnBatchMode.setAttribute('aria-pressed', String(state.batchMode));
    const count = state.selectedMap.size;
    els.batchCount.textContent = String(count);
    els.batchExportBtn.disabled = count === 0;
  }

  function render() {
    const now = new Date();
    const p = Calc.getBeijingParts(now);
    els.clock.textContent = `北京时间 ${String(p.month).padStart(2, '0')}-${String(p.day).padStart(2, '0')} ${String(p.hour).padStart(2, '0')}:${String(p.minute).padStart(2, '0')}`;
    els.leadTimeLabel.textContent = formatLeadLabel(state.leadMinutes);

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
    lastRenderedRows = rows;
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

    syncBatchBar();
  }

  function openModal(mode, reminderItem) {
    state.modalMode = mode;
    state.pendingItem = reminderItem || null;
    state.tempLeadMinutes = state.leadMinutes;

    if (mode === 'single' && reminderItem) {
      els.modalTitle.textContent = '导出手机日历提醒';
      els.modalPreview.hidden = false;
      els.modalPreview.innerHTML = `
        <strong>${escapeHtml(reminderItem.venueName)}</strong>
        <div>目标参观日：${escapeHtml(Calc.formatFullDateWithWeekday(reminderItem.visitDate))}</div>
        <div>放票时间：${escapeHtml(reminderItem.openDateTimeStr)}（北京时间）</div>
        <div>预约渠道：${escapeHtml(reminderItem.channel)}</div>
      `;
      els.modalConfirm.textContent = '确认导出 .ics 日历';
    } else {
      els.modalTitle.textContent = '默认日历提醒设置';
      els.modalPreview.hidden = true;
      els.modalConfirm.textContent = '保存偏好';
    }

    updateLeadChips();
    els.modal.hidden = false;
  }

  function closeModal() {
    els.modal.hidden = true;
    state.pendingItem = null;
  }

  function updateLeadChips() {
    const buttons = els.leadOptions.querySelectorAll('.lead-chip');
    buttons.forEach((btn) => {
      const val = Number(btn.getAttribute('data-lead'));
      btn.setAttribute('aria-checked', String(val === state.tempLeadMinutes));
    });
  }

  function bindEvents() {
    els.wechatBannerClose.addEventListener('click', () => {
      els.wechatBanner.hidden = true;
    });

    els.tabToday.addEventListener('click', () => {
      if (state.mode === 'today') return;
      state.mode = 'today';
      state.selectedMap.clear();
      render();
    });

    els.tabTarget.addEventListener('click', () => {
      if (state.mode === 'target') return;
      state.mode = 'target';
      state.selectedMap.clear();
      render();
    });

    els.targetDateInput.addEventListener('change', (e) => {
      const val = e.target.value;
      if (Calc.parseDateStr(val)) {
        state.targetDate = val;
        state.selectedMap.clear();
        render();
      }
    });

    els.quickDates.addEventListener('click', (e) => {
      const btn = e.target.closest('.quick-date-btn');
      if (!btn) return;
      const d = btn.getAttribute('data-date');
      if (d) {
        state.targetDate = d;
        state.selectedMap.clear();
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

    els.btnBatchMode.addEventListener('click', () => {
      state.batchMode = !state.batchMode;
      if (!state.batchMode) {
        state.selectedMap.clear();
      }
      render();
    });

    els.btnReminderSettings.addEventListener('click', () => {
      openModal('settings', null);
    });

    els.btnAddVenue.addEventListener('click', () => openVenueModal(null));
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
        const venue = getVenues().find((item) => item.id === id && item.isCustom);
        if (venue) openVenueModal(venue);
        return;
      }

      const remindBtn = e.target.closest('[data-remind-id]');
      if (remindBtn) {
        const id = remindBtn.getAttribute('data-remind-id');
        const row = lastRenderedRows.find((r) => r.venue.id === id);
        if (row && row.reminderItem) {
          openModal('single', row.reminderItem);
        }
        return;
      }

      const toggleBatchBtn = e.target.closest('[data-toggle-batch]');
      if (toggleBatchBtn) {
        const id = toggleBatchBtn.getAttribute('data-toggle-batch');
        toggleBatchSelection(id);
      }
    });

    els.venueList.addEventListener('change', (e) => {
      const cb = e.target.closest('[data-batch-id]');
      if (!cb) return;
      toggleBatchSelection(cb.getAttribute('data-batch-id'));
    });

    els.batchSelectAll.addEventListener('click', () => {
      lastRenderedRows.forEach((row) => {
        if (row.reminderItem) {
          state.selectedMap.set(row.venue.id, row.reminderItem);
        }
      });
      render();
    });

    els.batchClear.addEventListener('click', () => {
      state.selectedMap.clear();
      render();
    });

    els.batchExportBtn.addEventListener('click', () => {
      const items = Array.from(state.selectedMap.values());
      if (items.length === 0) return;
      const content = Ics.generateIcsContent(items, state.leadMinutes, Date.now());
      const filename = `北京预约批量提醒-${items.length}个场馆.ics`;
      Ics.downloadIcsFile(content, filename);
      showToast(`已导出 ${items.length} 条日历提醒（${formatLeadLabel(state.leadMinutes)}）`);
    });

    els.leadOptions.addEventListener('click', (e) => {
      const btn = e.target.closest('.lead-chip');
      if (!btn) return;
      state.tempLeadMinutes = Number(btn.getAttribute('data-lead'));
      updateLeadChips();
    });

    els.modalClose.addEventListener('click', closeModal);
    els.modalCancel.addEventListener('click', closeModal);
    els.modal.addEventListener('click', (e) => {
      if (e.target === els.modal) closeModal();
    });

    els.modalConfirm.addEventListener('click', () => {
      state.leadMinutes = Storage.saveLeadMinutes(state.tempLeadMinutes);
      if (state.modalMode === 'single' && state.pendingItem) {
        const item = state.pendingItem;
        const content = Ics.generateIcsContent([item], state.leadMinutes, Date.now());
        const filename = `${item.venueName}-${item.visitDate}-放票提醒.ics`;
        Ics.downloadIcsFile(content, filename);
        showToast(`已导出「${item.venueName}」日历提醒（${formatLeadLabel(state.leadMinutes)}）`);
      } else {
        showToast(`默认提醒已设为「${formatLeadLabel(state.leadMinutes)}」`);
      }
      closeModal();
      render();
    });

    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && !els.modal.hidden) {
        closeModal();
      }
      if (e.key === 'Escape' && !els.venueModal.hidden) {
        closeVenueModal();
      }
    });
  }

  function openVenueModal(venue) {
    const isEdit = Boolean(venue);
    const rule = venue && venue.rule ? venue.rule : {};

    els.venueForm.reset();
    els.venueEditId.value = isEdit ? venue.id : '';
    els.venueName.value = isEdit ? venue.name : '';
    els.venueCategory.value = isEdit ? venue.category : 'museum';
    els.venueDistrict.value = isEdit ? venue.district || '' : '';
    els.venueChannel.value = isEdit ? venue.channel || '' : '';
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

    els.venueModalTitle.textContent = isEdit ? '编辑自定义场馆' : '添加自定义场馆';
    els.venueDeleteBtn.hidden = !isEdit;
    setVenueFormError('');
    updateVenueFormVisibility();
    els.venueModal.hidden = false;
    setTimeout(() => els.venueName.focus(), 0);
  }

  function closeVenueModal() {
    els.venueModal.hidden = true;
    setVenueFormError('');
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

  function handleVenueFormSubmit(event) {
    event.preventDefault();
    setVenueFormError('');

    try {
      const editingId = els.venueEditId.value;
      const name = els.venueName.value.trim();
      const channel = els.venueChannel.value.trim();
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

      const record = Storage.upsertCustomVenue({
        id: editingId || undefined,
        name,
        category: els.venueCategory.value,
        district: els.venueDistrict.value.trim() || '北京',
        channel,
        rule,
        ruleSummary: Calc.buildRuleSummary(rule),
        tips: els.venueTips.value.trim(),
        lastVerified: Calc.formatBeijingDate(Date.now())
      });

      state.selectedMap.delete(record.id);
      state.favorites = new Set(Storage.getFavorites());
      closeVenueModal();
      render();
      showToast(editingId ? `已更新「${record.name}」` : `已添加「${record.name}」`);
    } catch (error) {
      setVenueFormError(error.message || '保存失败，请检查填写内容');
    }
  }

  function handleVenueDelete() {
    const venueId = els.venueEditId.value;
    const venue = getVenues().find((item) => item.id === venueId && item.isCustom);
    if (!venue) return;
    if (!window.confirm(`确定删除自定义场馆「${venue.name}」吗？此操作只影响本机数据。`)) {
      return;
    }

    Storage.deleteCustomVenue(venueId);
    state.selectedMap.delete(venueId);
    state.favorites = new Set(Storage.getFavorites());
    closeVenueModal();
    render();
    showToast(`已删除「${venue.name}」`);
  }

  function toggleBatchSelection(venueId) {
    if (state.selectedMap.has(venueId)) {
      state.selectedMap.delete(venueId);
    } else {
      const row = lastRenderedRows.find((r) => r.venue.id === venueId);
      if (row && row.reminderItem) {
        state.selectedMap.set(venueId, row.reminderItem);
      }
    }
    render();
  }

  function init() {
    detectWeChat();
    const now = new Date();
    state.targetDate = getDefaultTargetDate(now);
    bindEvents();
    render();

    // 每 15 秒刷新一次倒计时与北京时间
    setInterval(render, 15000);
  }

  init();
})();
