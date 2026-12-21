'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');

const DEFAULT_DB_PATH = path.join(__dirname, 'data', 'booking.sqlite');

function createDatabase(dbPath, builtinVenues) {
  const targetPath = dbPath || process.env.BOOKING_DB_PATH || DEFAULT_DB_PATH;
  if (targetPath !== ':memory:') {
    fs.mkdirSync(path.dirname(targetPath), { recursive: true });
  }

  const db = new DatabaseSync(targetPath);
  db.exec('PRAGMA journal_mode = WAL;');
  db.exec('PRAGMA busy_timeout = 5000;');

  db.exec(`
    CREATE TABLE IF NOT EXISTS venues (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      category TEXT NOT NULL,
      district TEXT NOT NULL DEFAULT '北京',
      channel TEXT NOT NULL,
      source_url TEXT NOT NULL DEFAULT '',
      rule_json TEXT NOT NULL,
      rule_summary TEXT NOT NULL DEFAULT '',
      tips TEXT NOT NULL DEFAULT '',
      verification_status TEXT NOT NULL DEFAULT 'unverified',
      last_verified TEXT NOT NULL DEFAULT '',
      last_synced_at TEXT NOT NULL DEFAULT '',
      last_sync_status TEXT NOT NULL DEFAULT '',
      last_sync_error TEXT NOT NULL DEFAULT '',
      is_builtin INTEGER NOT NULL DEFAULT 0,
      updated_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS sync_logs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      venue_id TEXT NOT NULL DEFAULT '',
      venue_name TEXT NOT NULL DEFAULT '',
      trigger_type TEXT NOT NULL,
      source_url TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL,
      raw_excerpt TEXT NOT NULL DEFAULT '',
      parsed_rule_json TEXT NOT NULL DEFAULT '',
      error_message TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS sync_state (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
  `);

  function rowToVenue(row) {
    if (!row) return null;
    let rule = {};
    try {
      rule = JSON.parse(row.rule_json);
    } catch (_e) {
      rule = {};
    }
    return {
      id: row.id,
      name: row.name,
      category: row.category,
      district: row.district,
      channel: row.channel,
      sourceUrl: row.source_url || '',
      rule,
      ruleSummary: row.rule_summary || '',
      tips: row.tips || '',
      verificationStatus: row.verification_status || 'unverified',
      lastVerified: row.last_verified || '',
      lastSyncedAt: row.last_synced_at || '',
      lastSyncStatus: row.last_sync_status || '',
      lastSyncError: row.last_sync_error || '',
      isBuiltin: Boolean(row.is_builtin),
      isCustom: !row.is_builtin,
      updatedAt: row.updated_at || ''
    };
  }

  function seedBuiltinVenues(list) {
    if (!Array.isArray(list) || list.length === 0) return;
    const nowIso = new Date().toISOString();
    const insertStmt = db.prepare(`
      INSERT OR IGNORE INTO venues (
        id, name, category, district, channel, source_url,
        rule_json, rule_summary, tips, verification_status,
        last_verified, is_builtin, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?)
    `);
    const updateUnverifiedStmt = db.prepare(`
      UPDATE venues
      SET
        name = ?,
        category = ?,
        district = ?,
        channel = ?,
        source_url = ?,
        rule_json = ?,
        rule_summary = ?,
        tips = ?,
        updated_at = ?
      WHERE id = ? AND is_builtin = 1 AND verification_status = 'unverified'
    `);
    for (const v of list) {
      const ruleJson = JSON.stringify(v.rule || {});
      insertStmt.run(
        v.id,
        v.name,
        v.category || 'attraction',
        v.district || '北京',
        v.channel || '',
        v.sourceUrl || '',
        ruleJson,
        v.ruleSummary || '',
        v.tips || '',
        v.verificationStatus || 'unverified',
        v.lastVerified || '',
        nowIso
      );
      updateUnverifiedStmt.run(
        v.name,
        v.category || 'attraction',
        v.district || '北京',
        v.channel || '',
        v.sourceUrl || '',
        ruleJson,
        v.ruleSummary || '',
        v.tips || '',
        nowIso,
        v.id
      );
    }
  }

  if (Array.isArray(builtinVenues)) {
    seedBuiltinVenues(builtinVenues);
  }

  function listVenues() {
    const rows = db.prepare(`
      SELECT * FROM venues
      ORDER BY is_builtin ASC, updated_at DESC, id ASC
    `).all();
    return rows.map(rowToVenue);
  }

  function getVenueById(id) {
    const row = db.prepare('SELECT * FROM venues WHERE id = ?').get(id);
    return rowToVenue(row);
  }

  function getVenueByName(name) {
    const row = db.prepare('SELECT * FROM venues WHERE name = ?').get(name);
    return rowToVenue(row);
  }

  function upsertVenue(venue) {
    const nowIso = new Date().toISOString();
    const existing = venue.id ? getVenueById(venue.id) : null;
    const id = venue.id || `custom-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
    const isBuiltin = existing ? (existing.isBuiltin ? 1 : 0) : (venue.isBuiltin ? 1 : 0);

    db.prepare(`
      INSERT INTO venues (
        id, name, category, district, channel, source_url,
        rule_json, rule_summary, tips, verification_status,
        last_verified, last_synced_at, last_sync_status, last_sync_error,
        is_builtin, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        name = excluded.name,
        category = excluded.category,
        district = excluded.district,
        channel = excluded.channel,
        source_url = excluded.source_url,
        rule_json = excluded.rule_json,
        rule_summary = excluded.rule_summary,
        tips = excluded.tips,
        verification_status = excluded.verification_status,
        last_verified = excluded.last_verified,
        last_synced_at = excluded.last_synced_at,
        last_sync_status = excluded.last_sync_status,
        last_sync_error = excluded.last_sync_error,
        updated_at = excluded.updated_at
    `).run(
      id,
      venue.name,
      venue.category || 'attraction',
      venue.district || '北京',
      venue.channel || '',
      venue.sourceUrl != null ? venue.sourceUrl : (existing ? existing.sourceUrl : ''),
      JSON.stringify(venue.rule || {}),
      venue.ruleSummary || '',
      venue.tips || '',
      venue.verificationStatus || (existing ? existing.verificationStatus : 'manual'),
      venue.lastVerified != null ? venue.lastVerified : (existing ? existing.lastVerified : ''),
      venue.lastSyncedAt != null ? venue.lastSyncedAt : (existing ? existing.lastSyncedAt : ''),
      venue.lastSyncStatus != null ? venue.lastSyncStatus : (existing ? existing.lastSyncStatus : ''),
      venue.lastSyncError != null ? venue.lastSyncError : (existing ? existing.lastSyncError : ''),
      isBuiltin,
      nowIso
    );

    return getVenueById(id);
  }

  function updateVenueSyncStatus(id, fields) {
    const existing = getVenueById(id);
    if (!existing) return null;
    const nowIso = new Date().toISOString();
    db.prepare(`
      UPDATE venues
      SET
        rule_json = ?,
        rule_summary = ?,
        source_url = ?,
        verification_status = ?,
        last_verified = ?,
        last_synced_at = ?,
        last_sync_status = ?,
        last_sync_error = ?,
        updated_at = ?
      WHERE id = ?
    `).run(
      JSON.stringify(fields.rule || existing.rule),
      fields.ruleSummary != null ? fields.ruleSummary : existing.ruleSummary,
      fields.sourceUrl != null ? fields.sourceUrl : existing.sourceUrl,
      fields.verificationStatus || existing.verificationStatus,
      fields.lastVerified != null ? fields.lastVerified : existing.lastVerified,
      fields.lastSyncedAt != null ? fields.lastSyncedAt : existing.lastSyncedAt,
      fields.lastSyncStatus != null ? fields.lastSyncStatus : existing.lastSyncStatus,
      fields.lastSyncError != null ? fields.lastSyncError : existing.lastSyncError,
      nowIso,
      id
    );
    return getVenueById(id);
  }

  function deleteCustomVenue(id) {
    const existing = getVenueById(id);
    if (!existing) return { deleted: false, reason: 'not_found' };
    if (existing.isBuiltin) return { deleted: false, reason: 'builtin_protected' };
    db.prepare('DELETE FROM venues WHERE id = ? AND is_builtin = 0').run(id);
    return { deleted: true, venue: existing };
  }

  function addSyncLog(log) {
    const nowIso = new Date().toISOString();
    db.prepare(`
      INSERT INTO sync_logs (
        venue_id, venue_name, trigger_type, source_url,
        status, raw_excerpt, parsed_rule_json, error_message, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(
      log.venueId || '',
      log.venueName || '',
      log.triggerType || 'manual',
      log.sourceUrl || '',
      log.status || 'failed',
      log.rawExcerpt || '',
      log.parsedRule ? JSON.stringify(log.parsedRule) : '',
      log.errorMessage || '',
      nowIso
    );
  }

  function getRecentLogs(limit) {
    const safeLimit = Math.min(Math.max(Number(limit) || 20, 1), 100);
    return db.prepare(`
      SELECT * FROM sync_logs ORDER BY id DESC LIMIT ?
    `).all(safeLimit);
  }

  function getState(key) {
    const row = db.prepare('SELECT value, updated_at FROM sync_state WHERE key = ?').get(key);
    return row ? { value: row.value, updatedAt: row.updated_at } : null;
  }

  function setState(key, value) {
    const nowIso = new Date().toISOString();
    db.prepare(`
      INSERT INTO sync_state (key, value, updated_at)
      VALUES (?, ?, ?)
      ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
    `).run(key, String(value), nowIso);
  }

  /**
   * 原子检查并占用“1 分钟最多抓取 1 次”的全局限频窗口
   */
  function tryAcquireRateLimit(nowMs, windowMs) {
    const limitWindow = Number(windowMs) || 60_000;
    const now = Number(nowMs) || Date.now();
    const nowIso = new Date(now).toISOString();

    db.exec('BEGIN IMMEDIATE');
    try {
      const row = db.prepare("SELECT value FROM sync_state WHERE key = 'last_fetch_ms'").get();
      const lastMs = row ? Number(row.value) : 0;
      if (Number.isFinite(lastMs) && lastMs > 0 && now - lastMs < limitWindow) {
        const remainingMs = limitWindow - (now - lastMs);
        db.exec('ROLLBACK');
        return {
          allowed: false,
          retryAfterSec: Math.max(1, Math.ceil(remainingMs / 1000)),
          lastFetchMs: lastMs
        };
      }

      db.prepare(`
        INSERT INTO sync_state (key, value, updated_at)
        VALUES ('last_fetch_ms', ?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
      `).run(String(now), nowIso);
      db.exec('COMMIT');
      return { allowed: true, retryAfterSec: 0, lastFetchMs: now };
    } catch (err) {
      try { db.exec('ROLLBACK'); } catch (_e) {}
      throw err;
    }
  }

  /**
   * 原子判断当天（北京时间 YYYY-MM-DD）是否已尝试过首次打开自动同步
   */
  function tryAcquireDailySync(beijingDateStr, nowMs) {
    const now = Number(nowMs) || Date.now();
    const nowIso = new Date(now).toISOString();

    db.exec('BEGIN IMMEDIATE');
    try {
      const row = db.prepare("SELECT value FROM sync_state WHERE key = 'last_daily_sync_date'").get();
      if (row && row.value === beijingDateStr) {
        db.exec('ROLLBACK');
        return { shouldSync: false, lastDate: row.value };
      }

      db.prepare(`
        INSERT INTO sync_state (key, value, updated_at)
        VALUES ('last_daily_sync_date', ?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
      `).run(beijingDateStr, nowIso);
      db.prepare(`
        INSERT INTO sync_state (key, value, updated_at)
        VALUES ('last_fetch_ms', ?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
      `).run(String(now), nowIso);
      db.exec('COMMIT');
      return { shouldSync: true, lastDate: beijingDateStr };
    } catch (err) {
      try { db.exec('ROLLBACK'); } catch (_e) {}
      throw err;
    }
  }

  function close() {
    db.close();
  }

  return {
    db,
    path: targetPath,
    listVenues,
    getVenueById,
    getVenueByName,
    upsertVenue,
    updateVenueSyncStatus,
    deleteCustomVenue,
    addSyncLog,
    getRecentLogs,
    getState,
    setState,
    tryAcquireRateLimit,
    tryAcquireDailySync,
    close
  };
}

module.exports = { createDatabase, DEFAULT_DB_PATH };
