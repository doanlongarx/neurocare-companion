package com.neurocare.neurocare_companion.alarm

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import com.neurocare.neurocare_companion.MainActivity

/**
 * Schedules and cancels local OS alarms with:
 * - AlarmManager.setAlarmClock() (highest Doze priority) when canScheduleExactAlarms() == true
 * - Safe fallback setAndAllowWhileIdle() when revoked (never crashes)
 * - Scenario 5 protection: RTC drift compensation OR ELAPSED_REALTIME_WAKEUP during CLOCK_REVIEW_REQUIRED
 */
object NativeAlarmScheduler {

    const val EXTRA_DOSE_GROUP_ID = "extra_dose_group_id"
    const val EXTRA_REQUEST_CODE = "extra_request_code"

    fun syncAllAlarms(
        context: Context,
        slots: List<DirectBootAlarmSlot>,
        appliedVersion: Int,
    ): Map<String, Any> {
        // Cancel previously stored alarm IDs first
        val oldSlots = DirectBootAlarmStore.loadSlots(context)
        for (old in oldSlots) {
            cancelPendingIntent(context, old.requestCode)
        }

        DirectBootAlarmStore.saveSlots(context, slots, appliedVersion)
        return rescheduleAllFromDirectBootStore(context)
    }

    fun rescheduleAllFromDirectBootStore(context: Context): Map<String, Any> {
        val slots = DirectBootAlarmStore.loadSlots(context)
        val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val exactGranted = PermissionAndOemHelper.canScheduleExactAlarms(context)
        val clockReview = DirectBootAlarmStore.isClockReviewRequired(context)
        val driftMs = DirectBootAlarmStore.getCompensatedDriftMs(context)
        val useElapsed = DirectBootAlarmStore.shouldUseElapsedFallback(context)

        val nowRtc = System.currentTimeMillis()
        val nowElapsed = SystemClock.elapsedRealtime()
        val anchor = DirectBootAlarmStore.loadClockAnchor(context)
        val bootCount = PermissionAndOemHelper.getBootCount(context)

        var scheduledCount = 0
        val failedIds = mutableListOf<String>()

        for (slot in slots) {
            val operation = buildAlarmPendingIntent(context, slot)
            try {
                if (clockReview && useElapsed && anchor != null && anchor.bootCount == bootCount) {
                    // Immune to further manual RTC wall-clock manipulation while awaiting Caregiver decision
                    val expectedNowUtc =
                        anchor.serverUtcMs + (nowElapsed - anchor.elapsedRealtimeMs)
                    val remainingMs = slot.triggerUtcMs - expectedNowUtc
                    if (remainingMs <= -60_000L) continue
                    val targetElapsed = nowElapsed + maxOf(1_000L, remainingMs)
                    if (exactGranted) {
                        am.setExactAndAllowWhileIdle(
                            AlarmManager.ELAPSED_REALTIME_WAKEUP,
                            targetElapsed,
                            operation,
                        )
                    } else {
                        am.setAndAllowWhileIdle(
                            AlarmManager.ELAPSED_REALTIME_WAKEUP,
                            targetElapsed,
                            operation,
                        )
                    }
                    scheduledCount++
                } else {
                    // Compensate RTC offset if manual clock shift occurred (Scenario 5)
                    val effectiveRtcTrigger =
                        if (clockReview && driftMs != 0L) slot.triggerUtcMs + driftMs
                        else slot.triggerUtcMs

                    if (effectiveRtcTrigger <= nowRtc - 60_000L) continue
                    val triggerAt = maxOf(nowRtc + 1_000L, effectiveRtcTrigger)

                    if (exactGranted) {
                        val showIntent = buildShowActivityPendingIntent(context, slot)
                        am.setAlarmClock(
                            AlarmManager.AlarmClockInfo(triggerAt, showIntent),
                            operation,
                        )
                    } else {
                        am.setAndAllowWhileIdle(
                            AlarmManager.RTC_WAKEUP,
                            triggerAt,
                            operation,
                        )
                    }
                    scheduledCount++
                }
            } catch (_: Exception) {
                failedIds.add(slot.doseGroupId)
            }
        }

        return mapOf(
            "scheduledCount" to scheduledCount,
            "exactAlarmUsed" to exactGranted,
            "clockReviewCompensated" to clockReview,
            "failedIds" to failedIds,
        )
    }

    fun cancelDoseGroup(context: Context, doseGroupId: String) {
        val slots = DirectBootAlarmStore.loadSlots(context)
        for (slot in slots.filter { it.doseGroupId == doseGroupId }) {
            cancelPendingIntent(context, slot.requestCode)
        }
        DirectBootAlarmStore.removeSlotByGroupId(context, doseGroupId)
        AlarmRingtoneForegroundService.stop(context)
    }

    private fun cancelPendingIntent(context: Context, requestCode: Int) {
        val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val intent = Intent(context, AlarmReceiver::class.java)
        val pi = PendingIntent.getBroadcast(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
        )
        if (pi != null) {
            am.cancel(pi)
            pi.cancel()
        }
    }

    private fun buildAlarmPendingIntent(
        context: Context,
        slot: DirectBootAlarmSlot,
    ): PendingIntent {
        val intent = Intent(context, AlarmReceiver::class.java).apply {
            action = "com.neurocare.neurocare_companion.ACTION_MED_ALARM"
            putExtra(EXTRA_DOSE_GROUP_ID, slot.doseGroupId)
            putExtra(EXTRA_REQUEST_CODE, slot.requestCode)
        }
        return PendingIntent.getBroadcast(
            context,
            slot.requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun buildShowActivityPendingIntent(
        context: Context,
        slot: DirectBootAlarmSlot,
    ): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_DOSE_GROUP_ID, slot.doseGroupId)
        }
        return PendingIntent.getActivity(
            context,
            slot.requestCode + 100_000,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}
