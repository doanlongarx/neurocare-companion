package com.neurocare.neurocare_companion.alarm

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject

data class DirectBootAlarmSlot(
    val doseGroupId: String,
    val requestCode: Int,
    val triggerUtcMs: Long,
    val repeatMinutes: Int,
)

data class ClockAnchor(
    val serverUtcMs: Long,
    val elapsedRealtimeMs: Long,
    val bootCount: Int,
    val timezoneId: String,
    val utcOffsetMin: Int,
)

/**
 * Device-Encrypted Storage (Direct Boot safe — works BEFORE first unlock in LOCKED_BOOT_COMPLETED).
 * STRICT PRIVACY RULE: NEVER stores drug names, patient names, or any PHI.
 * Stores ONLY opaque doseGroupId + trigger timestamps + monotonic clock anchor.
 */
object DirectBootAlarmStore {
    private const val PREF_NAME = "neurocare_direct_boot_store_v1"
    private const val KEY_SLOTS = "slots_json"
    private const val KEY_APPLIED_VERSION = "applied_version"
    private const val KEY_ANCHOR_SERVER_UTC = "anchor_server_utc"
    private const val KEY_ANCHOR_ELAPSED = "anchor_elapsed"
    private const val KEY_ANCHOR_BOOT_COUNT = "anchor_boot_count"
    private const val KEY_ANCHOR_TZ = "anchor_tz"
    private const val KEY_ANCHOR_OFFSET_MIN = "anchor_offset_min"
    private const val KEY_CLOCK_REVIEW_REQUIRED = "clock_review_required"
    private const val KEY_COMPENSATED_DRIFT_MS = "compensated_drift_ms"
    private const val KEY_USE_ELAPSED_FALLBACK = "use_elapsed_fallback"
    private const val KEY_PENDING_TRIGGER_GROUP = "pending_trigger_group_id"
    private const val KEY_PENDING_ANOMALY_JSON = "pending_clock_anomaly_json"

    private fun prefs(context: Context): SharedPreferences {
        val deContext = context.createDeviceProtectedStorageContext()
        return deContext.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
    }

    fun saveSlots(context: Context, slots: List<DirectBootAlarmSlot>, appliedVersion: Int) {
        val arr = JSONArray()
        for (s in slots) {
            arr.put(
                JSONObject().apply {
                    put("doseGroupId", s.doseGroupId)
                    put("requestCode", s.requestCode)
                    put("triggerUtcMs", s.triggerUtcMs)
                    put("repeatMinutes", s.repeatMinutes)
                }
            )
        }
        prefs(context).edit()
            .putString(KEY_SLOTS, arr.toString())
            .putInt(KEY_APPLIED_VERSION, appliedVersion)
            .apply()
    }

    fun loadSlots(context: Context): List<DirectBootAlarmSlot> {
        val raw = prefs(context).getString(KEY_SLOTS, null) ?: return emptyList()
        val result = mutableListOf<DirectBootAlarmSlot>()
        try {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                val obj = arr.getJSONObject(i)
                result.add(
                    DirectBootAlarmSlot(
                        doseGroupId = obj.getString("doseGroupId"),
                        requestCode = obj.getInt("requestCode"),
                        triggerUtcMs = obj.getLong("triggerUtcMs"),
                        repeatMinutes = obj.optInt("repeatMinutes", 10),
                    )
                )
            }
        } catch (_: Exception) {
            return emptyList()
        }
        return result
    }

    fun removeSlotByGroupId(context: Context, doseGroupId: String) {
        val remaining = loadSlots(context).filterNot { it.doseGroupId == doseGroupId }
        val ver = prefs(context).getInt(KEY_APPLIED_VERSION, 0)
        saveSlots(context, remaining, ver)
    }

    fun saveClockAnchor(context: Context, anchor: ClockAnchor) {
        prefs(context).edit()
            .putLong(KEY_ANCHOR_SERVER_UTC, anchor.serverUtcMs)
            .putLong(KEY_ANCHOR_ELAPSED, anchor.elapsedRealtimeMs)
            .putInt(KEY_ANCHOR_BOOT_COUNT, anchor.bootCount)
            .putString(KEY_ANCHOR_TZ, anchor.timezoneId)
            .putInt(KEY_ANCHOR_OFFSET_MIN, anchor.utcOffsetMin)
            .putBoolean(KEY_CLOCK_REVIEW_REQUIRED, false)
            .putLong(KEY_COMPENSATED_DRIFT_MS, 0L)
            .putBoolean(KEY_USE_ELAPSED_FALLBACK, false)
            .apply()
    }

    fun loadClockAnchor(context: Context): ClockAnchor? {
        val p = prefs(context)
        val serverUtc = p.getLong(KEY_ANCHOR_SERVER_UTC, -1L)
        if (serverUtc <= 0L) return null
        return ClockAnchor(
            serverUtcMs = serverUtc,
            elapsedRealtimeMs = p.getLong(KEY_ANCHOR_ELAPSED, 0L),
            bootCount = p.getInt(KEY_ANCHOR_BOOT_COUNT, 0),
            timezoneId = p.getString(KEY_ANCHOR_TZ, "Asia/Ho_Chi_Minh") ?: "Asia/Ho_Chi_Minh",
            utcOffsetMin = p.getInt(KEY_ANCHOR_OFFSET_MIN, 420),
        )
    }

    fun setClockReviewState(
        context: Context,
        reviewRequired: Boolean,
        compensatedDriftMs: Long,
        useElapsedFallback: Boolean,
    ) {
        prefs(context).edit()
            .putBoolean(KEY_CLOCK_REVIEW_REQUIRED, reviewRequired)
            .putLong(KEY_COMPENSATED_DRIFT_MS, compensatedDriftMs)
            .putBoolean(KEY_USE_ELAPSED_FALLBACK, useElapsedFallback)
            .apply()
    }

    fun isClockReviewRequired(context: Context): Boolean =
        prefs(context).getBoolean(KEY_CLOCK_REVIEW_REQUIRED, false)

    fun getCompensatedDriftMs(context: Context): Long =
        prefs(context).getLong(KEY_COMPENSATED_DRIFT_MS, 0L)

    fun shouldUseElapsedFallback(context: Context): Boolean =
        prefs(context).getBoolean(KEY_USE_ELAPSED_FALLBACK, false)

    fun setPendingTriggerGroup(context: Context, doseGroupId: String?) {
        prefs(context).edit().putString(KEY_PENDING_TRIGGER_GROUP, doseGroupId).apply()
    }

    fun consumePendingTriggerGroup(context: Context): String? {
        val p = prefs(context)
        val id = p.getString(KEY_PENDING_TRIGGER_GROUP, null)
        if (id != null) {
            p.edit().remove(KEY_PENDING_TRIGGER_GROUP).apply()
        }
        return id
    }

    fun savePendingClockAnomaly(context: Context, json: JSONObject) {
        prefs(context).edit().putString(KEY_PENDING_ANOMALY_JSON, json.toString()).apply()
    }

    fun consumePendingClockAnomaly(context: Context): Map<String, Any>? {
        val p = prefs(context)
        val raw = p.getString(KEY_PENDING_ANOMALY_JSON, null) ?: return null
        p.edit().remove(KEY_PENDING_ANOMALY_JSON).apply()
        return try {
            val obj = JSONObject(raw)
            mapOf(
                "anomalyType" to obj.getString("anomalyType"),
                "previousTz" to obj.getString("previousTz"),
                "detectedTz" to obj.getString("detectedTz"),
                "driftSeconds" to obj.getInt("driftSeconds"),
                "autoTimeEnabled" to obj.getBoolean("autoTimeEnabled"),
            )
        } catch (_: Exception) {
            null
        }
    }
}
