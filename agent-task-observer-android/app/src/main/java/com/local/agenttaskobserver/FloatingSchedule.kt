package com.local.agenttaskobserver

import java.util.Calendar
import java.util.Locale

object FloatingSchedule {
    const val DEFAULT_HIDE_START_MINUTE = 22 * 60 // 22:00
    const val DEFAULT_HIDE_END_MINUTE = 9 * 60    // 09:00

    fun clampMinute(minute: Int): Int = ((minute % 1440) + 1440) % 1440

    fun formatMinute(minute: Int): String {
        val m = clampMinute(minute)
        return String.format(Locale.US, "%02d:%02d", m / 60, m % 60)
    }

    fun rangeLabel(startMinute: Int, endMinute: Int): String =
        "${formatMinute(startMinute)}–${formatMinute(endMinute)}"

    /**
     * Parses a user-entered positive duration into total minutes (clamped to [1, maxMinutes]).
     * Returns null when blank, non-numeric, or <= 0.
     */
    fun parseDurationMinutes(
        rawValue: String,
        isHours: Boolean,
        maxMinutes: Int = 7 * 24 * 60
    ): Int? {
        val value = rawValue.trim().toIntOrNull() ?: return null
        if (value <= 0) return null
        val minutes = if (isHours) {
            if (value > maxMinutes / 60) maxMinutes else value * 60
        } else {
            value.coerceAtMost(maxMinutes)
        }
        return minutes.coerceIn(1, maxMinutes)
    }

    fun formatDurationMinutes(minutes: Int): String {
        val total = minutes.coerceAtLeast(1)
        val hours = total / 60
        val mins = total % 60
        return when {
            hours == 0 -> "$mins 分钟"
            mins == 0 -> "$hours 小时"
            else -> "$hours 小时 $mins 分钟"
        }
    }

    fun currentMinuteOfDay(nowMs: Long = System.currentTimeMillis()): Int {
        val cal = Calendar.getInstance().apply { timeInMillis = nowMs }
        return cal.get(Calendar.HOUR_OF_DAY) * 60 + cal.get(Calendar.MINUTE)
    }

    /**
     * Returns true when [minuteOfDay] falls inside [startMinute, endMinute).
     * Supports overnight windows such as 22:00-09:00. Equal start/end means all day.
     */
    fun isWithinDailyRange(startMinute: Int, endMinute: Int, minuteOfDay: Int): Boolean {
        val s = clampMinute(startMinute)
        val e = clampMinute(endMinute)
        val now = clampMinute(minuteOfDay)
        if (s == e) return true
        return if (s < e) {
            now in s until e
        } else {
            now >= s || now < e
        }
    }

    fun shouldShowOverlay(
        enabled: Boolean,
        hasPermission: Boolean,
        appInForeground: Boolean,
        manualHidden: Boolean,
        hideUntilMs: Long,
        nowMs: Long,
        scheduleEnabled: Boolean,
        startMinute: Int,
        endMinute: Int,
        minuteOfDay: Int = currentMinuteOfDay(nowMs)
    ): Boolean {
        if (!enabled || !hasPermission || appInForeground || manualHidden) return false
        if (hideUntilMs > nowMs) return false
        if (scheduleEnabled && isWithinDailyRange(startMinute, endMinute, minuteOfDay)) return false
        return true
    }
}
