package com.neurocare.neurocare_companion.alarm

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.RingtoneManager
import androidx.core.app.NotificationCompat
import com.neurocare.neurocare_companion.MainActivity
import com.neurocare.neurocare_companion.R

/**
 * Manages PHI-free Medication Alarm Notifications & Fallback USAGE_ALARM Channel.
 * Lock-screen text is strictly generic ("Đến giờ kiểm tra thuốc") — drug names/photos
 * are shown only inside the app UI.
 */
object AlarmNotificationHelper {
    const val CHANNEL_FGS_SILENT = "neurocare_alarm_fgs_v1"
    const val CHANNEL_FALLBACK_ALARM_SOUND = "neurocare_alarm_fallback_sound_v1"
    const val CHANNEL_CAREGIVER_ALERTS = "neurocare_caregiver_alerts_v1"
    const val NOTIF_ID_ACTIVE_ALARM = 9101

    fun ensureChannels(context: Context) {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // Channel 1: High-priority Full-Screen notification while ForegroundService plays fade-in chime + caregiver voice
        val fgsChannel = NotificationChannel(
            CHANNEL_FGS_SILENT,
            "Nhắc uống thuốc (Âm báo giọng người thân)",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "Hiển thị toàn màn hình khi đến giờ uống thuốc"
            setSound(null, null)
            enableVibration(false)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            setBypassDnd(true)
        }

        // Channel 2: Fallback USAGE_ALARM ringtone channel used if OS blocks starting ForegroundService from background
        val alarmUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        val alarmAttrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

        val fallbackChannel = NotificationChannel(
            CHANNEL_FALLBACK_ALARM_SOUND,
            "Nhắc uống thuốc (Chuông dự phòng hệ thống)",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "Phát chuông kênh báo thức khi hệ thống hạn chế dịch vụ nền"
            setSound(alarmUri, alarmAttrs)
            enableVibration(true)
            vibrationPattern = longArrayOf(0, 500, 350, 500, 350, 700)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            setBypassDnd(true)
        }

        val caregiverChannel = NotificationChannel(
            CHANNEL_CAREGIVER_ALERTS,
            "Cảnh báo & Cập nhật Người chăm sóc",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "Thông báo Watchdog, đồng bộ lịch thuốc và cập nhật phiên bản ứng dụng"
            enableVibration(true)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        }

        nm.createNotificationChannel(fgsChannel)
        nm.createNotificationChannel(fallbackChannel)
        nm.createNotificationChannel(caregiverChannel)
    }

    fun showCaregiverNotification(
        context: Context,
        notifId: Int,
        title: String,
        body: String,
    ) {
        ensureChannels(context)
        val openIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            context,
            notifId,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notif = NotificationCompat.Builder(context, CHANNEL_CAREGIVER_ALERTS)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()

        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(notifId, notif)
    }

    fun buildAlarmNotification(
        context: Context,
        doseGroupId: String,
        useFallbackSoundChannel: Boolean,
    ): Notification {
        ensureChannels(context)

        val openIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(NativeAlarmScheduler.EXTRA_DOSE_GROUP_ID, doseGroupId)
        }

        val fullScreenPendingIntent = PendingIntent.getActivity(
            context,
            doseGroupId.hashCode(),
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val channelId = if (useFallbackSoundChannel) {
            CHANNEL_FALLBACK_ALARM_SOUND
        } else {
            CHANNEL_FGS_SILENT
        }

        return NotificationCompat.Builder(context, channelId)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("NeuroCare — Đến giờ kiểm tra thuốc")
            .setContentText("Chạm để xem ảnh viên thuốc và xác nhận.")
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(true)
            .setAutoCancel(false)
            .setContentIntent(fullScreenPendingIntent)
            .setFullScreenIntent(fullScreenPendingIntent, true)
            .build()
    }
}
