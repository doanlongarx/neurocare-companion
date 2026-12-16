package com.neurocare.neurocare_companion.alarm

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.UserManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import androidx.core.app.ServiceCompat
import java.io.File

/**
 * Plays gentle ascending alarm chime alternating with Caregiver's pre-recorded voice
 * strictly on AudioAttributes.USAGE_ALARM (audible even when media volume is muted).
 * API 28 safe via ServiceCompat.startForeground().
 */
class AlarmRingtoneForegroundService : Service() {

    private var mediaPlayer: MediaPlayer? = null
    private val handler = Handler(Looper.getMainLooper())
    private var currentVolume = 0.15f
    private var currentDoseGroupId: String = ""

    private val volumeFadeRunnable = object : Runnable {
        override fun run() {
            if (currentVolume < 0.85f) {
                currentVolume = minOf(0.85f, currentVolume + 0.07f)
                mediaPlayer?.setVolume(currentVolume, currentVolume)
                handler.postDelayed(this, 1500L)
            }
        }
    }

    private val autoStopRunnable = Runnable {
        stopSelf()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopAlarmPlayback()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }

        currentDoseGroupId = intent?.getStringExtra(NativeAlarmScheduler.EXTRA_DOSE_GROUP_ID) ?: ""
        val notification = AlarmNotificationHelper.buildAlarmNotification(
            this,
            currentDoseGroupId,
            useFallbackSoundChannel = false,
        )

        // Strict API 28 vs API 29+ branching via ServiceCompat (prevents NoSuchMethodError on Android 9)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceCompat.startForeground(
                this,
                AlarmNotificationHelper.NOTIF_ID_ACTIVE_ALARM,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
            )
        } else {
            startForeground(AlarmNotificationHelper.NOTIF_ID_ACTIVE_ALARM, notification)
        }

        startGentleAlarmPlayback()
        startGentleVibration()

        // Safety auto-stop after 3 minutes so phone never rings indefinitely if unattended
        handler.removeCallbacks(autoStopRunnable)
        handler.postDelayed(autoStopRunnable, 180_000L)

        return START_NOT_STICKY
    }

    private fun startGentleAlarmPlayback() {
        stopAlarmPlayback()
        currentVolume = 0.15f

        val voiceFile = findCaregiverVoiceIfUnlocked(currentDoseGroupId)
        val alarmAttrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()

        try {
            val mp = MediaPlayer().apply {
                setAudioAttributes(alarmAttrs)
                isLooping = true
                if (voiceFile != null && voiceFile.exists()) {
                    setDataSource(voiceFile.absolutePath)
                } else {
                    val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
                        ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                    setDataSource(applicationContext, uri)
                }
                prepare()
                setVolume(currentVolume, currentVolume)
                start()
            }
            mediaPlayer = mp
            handler.postDelayed(volumeFadeRunnable, 1500L)
        } catch (_: Exception) {
            // Fallback silently to system notification channel if audio codec fails
            AlarmEventBus.emit(
                mapOf("type" to "AUDIO_PLAYBACK_ERROR", "doseGroupId" to currentDoseGroupId)
            )
        }
    }

    /**
     * Direct Boot Safe: NEVER touches credential-encrypted filesDir while user is locked!
     */
    private fun findCaregiverVoiceIfUnlocked(doseGroupId: String): File? {
        if (doseGroupId.isEmpty()) return null
        val um = getSystemService(Context.USER_SERVICE) as? UserManager
        if (um != null && !um.isUserUnlocked) return null
        val dir = File(filesDir, "voice_reminders")
        val m4a = File(dir, "$doseGroupId.m4a")
        if (m4a.exists()) return m4a
        val wav = File(dir, "$doseGroupId.wav")
        return if (wav.exists()) wav else null
    }

    @Suppress("DEPRECATION")
    private fun startGentleVibration() {
        try {
            val pattern = longArrayOf(0, 450, 400, 450, 1200)
            val effect = VibrationEffect.createWaveform(pattern, 0)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
                vm.defaultVibrator.vibrate(effect)
            } else {
                val v = getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                v.vibrate(effect)
            }
        } catch (_: Exception) {
            // Ignore vibration hardware restrictions
        }
    }

    @Suppress("DEPRECATION")
    private fun stopAlarmPlayback() {
        handler.removeCallbacks(volumeFadeRunnable)
        handler.removeCallbacks(autoStopRunnable)
        val mp = mediaPlayer
        mediaPlayer = null
        if (mp != null) {
            try {
                // Soft ramp down to 0 before pause/stop to prevent speaker DC-offset click/pop
                mp.setVolume(0f, 0f)
                if (mp.isPlaying) {
                    mp.pause()
                }
                mp.stop()
                mp.release()
            } catch (_: Exception) {
                try {
                    mp.release()
                } catch (_: Exception) {
                }
            }
        }

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
                vm.defaultVibrator.cancel()
            } else {
                val v = getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                v.cancel()
            }
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        stopAlarmPlayback()
        super.onDestroy()
    }

    companion object {
        const val ACTION_STOP = "com.neurocare.neurocare_companion.STOP_ALARM_AUDIO"

        fun stop(context: Context) {
            val intent = Intent(context, AlarmRingtoneForegroundService::class.java).apply {
                action = ACTION_STOP
            }
            try {
                context.stopService(intent)
            } catch (_: Exception) {
            }
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
            nm.cancel(AlarmNotificationHelper.NOTIF_ID_ACTIVE_ALARM)
        }
    }
}
