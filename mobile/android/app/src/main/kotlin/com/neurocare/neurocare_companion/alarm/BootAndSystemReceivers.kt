package com.neurocare.neurocare_companion.alarm

import android.app.ForegroundServiceStartNotAllowedException
import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import org.json.JSONObject
import java.util.TimeZone

/**
 * In-process EventChannel bridge from Native BroadcastReceivers -> Flutter UI.
 */
object AlarmEventBus {
    @Volatile
    var listener: ((Map<String, Any>) -> Unit)? = null

    fun emit(event: Map<String, Any>) {
        listener?.invoke(event)
    }
}

/**
 * Isolated @RequiresApi(31) helper so Android 9 (API 28) ART verifier never throws NoClassDefFoundError
 * referencing ForegroundServiceStartNotAllowedException directly inside AlarmReceiver.
 */
@RequiresApi(Build.VERSION_CODES.S)
private object Api31ExceptionGuard {
    fun isFgsStartNotAllowed(e: Throwable): Boolean {
        return e is ForegroundServiceStartNotAllowedException
    }
}

/**
 * Fires when scheduled medication alarm rings.
 * Wraps ForegroundService start in crash-proof try-catch falling back to NotificationChannel USAGE_ALARM.
 */
class AlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val doseGroupId = intent.getStringExtra(NativeAlarmScheduler.EXTRA_DOSE_GROUP_ID) ?: ""
        DirectBootAlarmStore.setPendingTriggerGroup(context, doseGroupId)

        val serviceIntent = Intent(context, AlarmRingtoneForegroundService::class.java).apply {
            putExtra(NativeAlarmScheduler.EXTRA_DOSE_GROUP_ID, doseGroupId)
        }

        var fgsStarted = false
        var fgsBlockedReason = ""
        try {
            ContextCompat.startForegroundService(context, serviceIntent)
            fgsStarted = true
        } catch (e: IllegalStateException) {
            val isFgsBlocked = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                Api31ExceptionGuard.isFgsStartNotAllowed(e)
            fgsBlockedReason = if (isFgsBlocked) {
                "ForegroundServiceStartNotAllowedException"
            } else {
                "IllegalStateException:${e.message}"
            }
        } catch (e: SecurityException) {
            fgsBlockedReason = "SecurityException:${e.message}"
        }

        if (!fgsStarted) {
            // MANDATORY SAFETY FALLBACK: Never lose alarm sound!
            // Post high-priority notification on USAGE_ALARM channel with FullScreenIntent.
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val fallbackNotif = AlarmNotificationHelper.buildAlarmNotification(
                context,
                doseGroupId,
                useFallbackSoundChannel = true,
            )
            nm.notify(AlarmNotificationHelper.NOTIF_ID_ACTIVE_ALARM, fallbackNotif)
        }

        AlarmEventBus.emit(
            mapOf(
                "type" to "ALARM_TRIGGERED",
                "doseGroupId" to doseGroupId,
                "fgsStarted" to fgsStarted,
                "fallbackReason" to fgsBlockedReason,
                "triggeredAtUtcMs" to System.currentTimeMillis(),
            )
        )
    }
}

/**
 * Direct Boot Safe Reboot Receiver:
 * - LOCKED_BOOT_COMPLETED: strictly reads ONLY PHI-free Device-Encrypted Storage (NO SQLCipher / Keystore!)
 * - USER_UNLOCKED / BOOT_COMPLETED: also verifies Settings.Global.AUTO_TIME == 0 after offline reboot (Scenario 5).
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        val res = NativeAlarmScheduler.rescheduleAllFromDirectBootStore(context)

        if (action == Intent.ACTION_USER_UNLOCKED || action == Intent.ACTION_BOOT_COMPLETED) {
            val anchor = DirectBootAlarmStore.loadClockAnchor(context)
            val currentBootCount = PermissionAndOemHelper.getBootCount(context)
            val autoTimeOn = PermissionAndOemHelper.isAutoTimeEnabled(context)

            if (anchor != null && currentBootCount != anchor.bootCount && !autoTimeOn) {
                val tz = TimeZone.getDefault().id
                DirectBootAlarmStore.savePendingClockAnomaly(
                    context,
                    JSONObject().apply {
                        put("anomalyType", "AUTO_TIME_DISABLED_AFTER_REBOOT")
                        put("previousTz", anchor.timezoneId)
                        put("detectedTz", tz)
                        put("driftSeconds", 0)
                        put("autoTimeEnabled", false)
                    }
                )
                AlarmEventBus.emit(
                    mapOf(
                        "type" to "CLOCK_MANUALLY_CHANGED",
                        "anomalyType" to "AUTO_TIME_DISABLED_AFTER_REBOOT",
                        "previousTz" to anchor.timezoneId,
                        "detectedTz" to tz,
                        "driftSeconds" to 0,
                        "autoTimeEnabled" to false,
                    )
                )
            }
        }

        AlarmEventBus.emit(
            mapOf(
                "type" to "BOOT_RESCHEDULED",
                "action" to action,
                "scheduledCount" to (res["scheduledCount"] ?: 0),
            )
        )
    }
}

/**
 * Immediately reschedules all alarms when SCHEDULE_EXACT_ALARM is granted,
 * or downgrades cleanly and notifies Caregivers when revoked.
 */
class ExactAlarmPermissionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val granted = PermissionAndOemHelper.canScheduleExactAlarms(context)
        val res = NativeAlarmScheduler.rescheduleAllFromDirectBootStore(context)

        AlarmEventBus.emit(
            mapOf(
                "type" to if (granted) "PERMISSION_RESTORED" else "PERMISSION_REVOKED",
                "permission" to "SCHEDULE_EXACT_ALARM",
                "granted" to granted,
                "scheduledCount" to (res["scheduledCount"] ?: 0),
            )
        )
    }
}

/**
 * SCENARIO 5: Detects timezone changes & manual clock shifts (> 2 min vs monotonic elapsedRealtime).
 * NEVER silently shifts medication schedule to new time/timezone:
 * actively compensates RTC offset (or switches to ELAPSED_REALTIME_WAKEUP) during CLOCK_REVIEW_REQUIRED
 * and alerts Caregiver to choose Keep Old TZ vs Apply New TZ.
 */
class TimeChangeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val anchor = DirectBootAlarmStore.loadClockAnchor(context) ?: return
        val currentTz = TimeZone.getDefault()
        val nowRtc = System.currentTimeMillis()
        val nowElapsed = SystemClock.elapsedRealtime()
        val currentOffsetMin = currentTz.getOffset(nowRtc) / 60_000
        val currentBootCount = PermissionAndOemHelper.getBootCount(context)
        val autoTimeEnabled = PermissionAndOemHelper.isAutoTimeEnabled(context)

        val tzChanged = currentTz.id != anchor.timezoneId || currentOffsetMin != anchor.utcOffsetMin
        var driftMs = 0L
        var manualShift = false
        if (currentBootCount == anchor.bootCount) {
            val expectedUtc = anchor.serverUtcMs + (nowElapsed - anchor.elapsedRealtimeMs)
            driftMs = nowRtc - expectedUtc
            if (kotlin.math.abs(driftMs) > 120_000L) {
                manualShift = true
            }
        }

        if (!tzChanged && !manualShift) return

        val anomalyType = if (tzChanged) "TIMEZONE_CHANGED" else "MANUAL_CLOCK_SHIFT"
        val useElapsedFallback = manualShift && currentBootCount == anchor.bootCount

        // Lock CLOCK_REVIEW_REQUIRED & actively compensate / switch to ELAPSED_REALTIME_WAKEUP
        // so alarms NEVER ring at the wrong time while waiting for Caregiver approval!
        DirectBootAlarmStore.setClockReviewState(
            context = context,
            reviewRequired = true,
            compensatedDriftMs = driftMs,
            useElapsedFallback = useElapsedFallback,
        )
        NativeAlarmScheduler.rescheduleAllFromDirectBootStore(context)

        val driftSeconds = (driftMs / 1000L).toInt()
        DirectBootAlarmStore.savePendingClockAnomaly(
            context,
            JSONObject().apply {
                put("anomalyType", anomalyType)
                put("previousTz", anchor.timezoneId)
                put("detectedTz", currentTz.id)
                put("driftSeconds", driftSeconds)
                put("autoTimeEnabled", autoTimeEnabled)
            }
        )

        AlarmEventBus.emit(
            mapOf(
                "type" to if (tzChanged) "TIMEZONE_CHANGED" else "CLOCK_MANUALLY_CHANGED",
                "anomalyType" to anomalyType,
                "previousTz" to anchor.timezoneId,
                "detectedTz" to currentTz.id,
                "driftSeconds" to driftSeconds,
                "autoTimeEnabled" to autoTimeEnabled,
            )
        )
    }
}
