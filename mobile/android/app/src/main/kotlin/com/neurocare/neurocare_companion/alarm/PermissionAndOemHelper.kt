package com.neurocare.neurocare_companion.alarm

import android.app.AlarmManager
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat
import java.util.TimeZone

/**
 * Strictly branched by Build.VERSION.SDK_INT for zero NoSuchMethodError
 * across Android 9 (API 28) -> Android 16 (API 36).
 */
object PermissionAndOemHelper {

    fun canScheduleExactAlarms(context: Context): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            am.canScheduleExactAlarms()
        } else {
            // API 28-30: exact alarms do not require special app access toggle
            true
        }
    }

    fun canUseFullScreenIntent(context: Context): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.canUseFullScreenIntent()
        } else {
            // API 28-33: granted at install time
            true
        }
    }

    fun areNotificationsEnabled(context: Context): Boolean {
        return NotificationManagerCompat.from(context).areNotificationsEnabled()
    }

    fun isIgnoringBatteryOptimizations(context: Context): Boolean {
        val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(context.packageName)
    }

    fun isAutoTimeEnabled(context: Context): Boolean {
        return try {
            Settings.Global.getInt(context.contentResolver, Settings.Global.AUTO_TIME, 1) == 1
        } catch (_: Exception) {
            true
        }
    }

    fun isAutoTimeZoneEnabled(context: Context): Boolean {
        return try {
            Settings.Global.getInt(context.contentResolver, Settings.Global.AUTO_TIME_ZONE, 1) == 1
        } catch (_: Exception) {
            true
        }
    }

    fun getBootCount(context: Context): Int {
        return try {
            Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT, 0)
        } catch (_: Exception) {
            0
        }
    }

    fun buildHealthSnapshot(context: Context): Map<String, Any> {
        val tz = TimeZone.getDefault()
        val now = System.currentTimeMillis()
        val offsetMin = tz.getOffset(now) / 60_000
        return mapOf(
            "platform" to "ANDROID",
            "apiLevel" to Build.VERSION.SDK_INT,
            "osVersion" to (Build.VERSION.RELEASE ?: "unknown"),
            "manufacturer" to (Build.MANUFACTURER ?: "unknown"),
            "model" to (Build.MODEL ?: "unknown"),
            "exactAlarmGranted" to canScheduleExactAlarms(context),
            "fullScreenIntentGranted" to canUseFullScreenIntent(context),
            "notificationsGranted" to areNotificationsEnabled(context),
            "batteryOptimizationIgnored" to isIgnoringBatteryOptimizations(context),
            "alarmKitStatus" to "NOT_APPLICABLE_ANDROID",
            "autoTimeEnabled" to isAutoTimeEnabled(context),
            "autoTimeZoneEnabled" to isAutoTimeZoneEnabled(context),
            "currentTimezoneId" to tz.id,
            "utcOffsetMin" to offsetMin,
            "wallClockUtcMs" to now,
            "elapsedRealtimeMs" to SystemClock.elapsedRealtime(),
            "bootCount" to getBootCount(context),
            "clockReviewRequired" to DirectBootAlarmStore.isClockReviewRequired(context),
            "oemBatteryGuide" to getOemBatteryGuide(Build.MANUFACTURER ?: ""),
        )
    }

    fun openPermissionSettings(context: Context, type: String): Boolean {
        val intent: Intent = when (type) {
            "exact_alarm" -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM).apply {
                        data = Uri.parse("package:${context.packageName}")
                    }
                } else {
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                        data = Uri.parse("package:${context.packageName}")
                    }
                }
            }
            "full_screen" -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT).apply {
                        data = Uri.parse("package:${context.packageName}")
                    }
                } else {
                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                        putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                    }
                }
            }
            "notifications" -> {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                }
            }
            "battery_guide" -> {
                Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            }
            else -> {
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.parse("package:${context.packageName}")
                }
            }
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun getOemBatteryGuide(manufacturer: String): String {
        val m = manufacturer.lowercase()
        return when {
            m.contains("samsung") ->
                "Samsung OneUI: Cài đặt → Ứng dụng → NeuroCare Companion → Pin → chọn 'Không hạn chế', và thêm app vào 'Ứng dụng không bao giờ ngủ' trong Chăm sóc thiết bị."
            m.contains("xiaomi") || m.contains("redmi") || m.contains("poco") ->
                "Xiaomi / HyperOS / MIUI: Cài đặt → Ứng dụng → NeuroCare Companion → bật 'Tự khởi chạy' và Trình tiết kiệm pin chọn 'Không hạn chế'."
            m.contains("oppo") || m.contains("realme") || m.contains("oneplus") ->
                "OPPO / Realme / ColorOS: Cài đặt → Quản lý ứng dụng → NeuroCare Companion → Mức sử dụng pin → bật 'Cho phép hoạt động nền' và 'Cho phép tự khởi động'."
            m.contains("vivo") ->
                "Vivo FuntouchOS: Cài đặt → Pin → Tiêu thụ năng lượng nền cao → bật cho NeuroCare Companion và cho phép Tự khởi động."
            else ->
                "Cài đặt → Ứng dụng → NeuroCare Companion → Pin → chọn 'Không hạn chế' (Unrestricted) để hệ điều hành không trì hoãn chuông nhắc thuốc."
        }
    }
}
