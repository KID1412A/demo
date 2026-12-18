(function (root) {
  'use strict';

  const KEYS = {
    favorites: 'bj_booking_favorites_v1',
    leadMinutes: 'bj_booking_lead_minutes_v1',
    customVenues: 'bj_booking_custom_venues_v1'
  };

  const VALID_LEAD_OPTIONS = [0, 5, 10, 15, 30];

  function safeReadJson(key, fallback) {
    try {
      if (typeof localStorage === 'undefined') return fallback;
      const raw = localStorage.getItem(key);
      if (!raw) return fallback;
      return JSON.parse(raw);
    } catch (_err) {
      return fallback;
    }
  }

  function safeWriteJson(key, value) {
    try {
      if (typeof localStorage === 'undefined') return false;
      localStorage.setItem(key, JSON.stringify(value));
      return true;
    } catch (_err) {
      return false;
    }
  }

  function getFavorites() {
    const list = safeReadJson(KEYS.favorites, []);
    return Array.isArray(list) ? list : [];
  }

  function saveFavorites(ids) {
    return safeWriteJson(KEYS.favorites, Array.from(new Set(ids)));
  }

  function toggleFavorite(venueId) {
    const set = new Set(getFavorites());
    if (set.has(venueId)) {
      set.delete(venueId);
    } else {
      set.add(venueId);
    }
    const next = Array.from(set);
    saveFavorites(next);
    return { favorites: next, isFavorite: set.has(venueId) };
  }

  function removeFavorite(venueId) {
    const next = getFavorites().filter((id) => id !== venueId);
    saveFavorites(next);
    return next;
  }

  function getLeadMinutes() {
    const val = Number(safeReadJson(KEYS.leadMinutes, 10));
    return VALID_LEAD_OPTIONS.includes(val) ? val : 10;
  }

  function saveLeadMinutes(minutes) {
    const num = Number(minutes);
    const safe = VALID_LEAD_OPTIONS.includes(num) ? num : 10;
    safeWriteJson(KEYS.leadMinutes, safe);
    return safe;
  }

  function getCustomVenues() {
    const list = safeReadJson(KEYS.customVenues, []);
    return Array.isArray(list) ? list : [];
  }

  function saveCustomVenues(venues) {
    return safeWriteJson(KEYS.customVenues, Array.isArray(venues) ? venues : []);
  }

  function upsertCustomVenue(venue) {
    const list = getCustomVenues();
    const id = venue.id || `custom-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
    const record = Object.assign({}, venue, { id, isCustom: true });
    const idx = list.findIndex((item) => item.id === id);
    if (idx >= 0) {
      list[idx] = record;
    } else {
      list.unshift(record);
    }
    saveCustomVenues(list);
    return record;
  }

  function deleteCustomVenue(venueId) {
    const next = getCustomVenues().filter((item) => item.id !== venueId);
    saveCustomVenues(next);
    removeFavorite(venueId);
    return next;
  }

  function getAllVenues(builtinVenues) {
    const custom = getCustomVenues().map((v) => Object.assign({}, v, { isCustom: true }));
    return custom.concat(builtinVenues || []);
  }

  const exported = {
    KEYS,
    VALID_LEAD_OPTIONS,
    getFavorites,
    saveFavorites,
    toggleFavorite,
    removeFavorite,
    getLeadMinutes,
    saveLeadMinutes,
    getCustomVenues,
    saveCustomVenues,
    upsertCustomVenue,
    deleteCustomVenue,
    getAllVenues
  };

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = exported;
  } else {
    root.BookingStorage = exported;
  }
})(typeof window !== 'undefined' ? window : globalThis);
