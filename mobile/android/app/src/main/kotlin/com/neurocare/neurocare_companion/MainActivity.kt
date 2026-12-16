package com.neurocare.neurocare_companion

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.view.WindowManager
import androidx.core.content.FileProvider
import java.io.File
import com.neurocare.neurocare_companion.alarm.AlarmEventBus
import com.neurocare.neurocare_companion.alarm.AlarmNotificationHelper
import com.neurocare.neurocare_companion.alarm.AlarmRingtoneForegroundService
import com.neurocare.neurocare_companion.alarm.ClockAnchor
import com.neurocare.neurocare_companion.alarm.DirectBootAlarmSlot
import com.neurocare.neurocare_companion.alarm.DirectBootAlarmStore
import com.neurocare.neurocare_companion.alarm.NativeAlarmScheduler
import com.neurocare.neurocare_companion.alarm.PermissionAndOemHelper
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.TimeZone

/**
 * Extends FlutterFragmentActivity (required for local_auth Biometrics on Android 9+).
 * Bridges MethodChannel('com.neurocare.companion/alarm_engine') & EventChannel('com.neurocare.companion/alarm_events').
 */
class MainActivity : FlutterFragmentActivity() {

    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Lock-screen wake support (API 27+ natively safe on minSdk = 28)
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        AlarmNotificationHelper.ensureChannels(this)
        handleAlarmIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleAlarmIntent(intent)
    }

    private fun handleAlarmIntent(intent: Intent?) {
        val doseGroupId = intent?.getStringExtra(NativeAlarmScheduler.EXTRA_DOSE_GROUP_ID)
        if (!doseGroupId.isNullOrEmpty()) {
            DirectBootAlarmStore.setPendingTriggerGroup(this, doseGroupId)
            emitToFlutter(
                mapOf(
                    "type" to "ALARM_OPENED",
                    "doseGroupId" to doseGroupId,
                )
            )
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.neurocare.companion/alarm_engine",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "checkSystemHealth" -> {
                    result.success(PermissionAndOemHelper.buildHealthSnapshot(applicationContext))
                }
                "requestPermission" -> {
                    val type = call.argument<String>("type") ?: ""
                    val opened = PermissionAndOemHelper.openPermissionSettings(applicationContext, type)
                    result.success(opened)
                }
                "syncAllAlarms" -> {
                    val appliedVersion = call.argument<Int>("appliedVersion") ?: 1
                    val rawSlots = call.argument<List<Map<String, Any>>>("slots") ?: emptyList()
                    val slots = rawSlots.mapNotNull { m ->
                        val id = m["doseGroupId"] as? String ?: return@mapNotNull null
                        val reqCode = (m["requestCode"] as? Number)?.toInt() ?: id.hashCode()
                        val triggerMs = (m["triggerUtcMs"] as? Number)?.toLong() ?: return@mapNotNull null
                        val repeatMin = (m["repeatMinutes"] as? Number)?.toInt() ?: 10
                        DirectBootAlarmSlot(id, reqCode, triggerMs, repeatMin)
                    }
                    val res = NativeAlarmScheduler.syncAllAlarms(
                        applicationContext,
                        slots,
                        appliedVersion,
                    )
                    result.success(res)
                }
                "cancelDoseGroupAlarm" -> {
                    val groupId = call.argument<String>("doseGroupId") ?: ""
                    NativeAlarmScheduler.cancelDoseGroup(applicationContext, groupId)
                    result.success(true)
                }
                "stopRingingAudio" -> {
                    AlarmRingtoneForegroundService.stop(applicationContext)
                    result.success(true)
                }
                "updateClockAnchor" -> {
                    val serverUtcMs = (call.argument<Number>("serverUtcMs"))?.toLong()
                        ?: System.currentTimeMillis()
                    val tz = TimeZone.getDefault()
                    val offsetMin = tz.getOffset(serverUtcMs) / 60_000
                    DirectBootAlarmStore.saveClockAnchor(
                        applicationContext,
                        ClockAnchor(
                            serverUtcMs = serverUtcMs,
                            elapsedRealtimeMs = SystemClock.elapsedRealtime(),
                            bootCount = PermissionAndOemHelper.getBootCount(applicationContext),
                            timezoneId = tz.id,
                            utcOffsetMin = offsetMin,
                        ),
                    )
                    result.success(true)
                }
                "consumePendingTriggerGroup" -> {
                    result.success(DirectBootAlarmStore.consumePendingTriggerGroup(applicationContext))
                }
                "consumePendingClockAnomaly" -> {
                    result.success(DirectBootAlarmStore.consumePendingClockAnomaly(applicationContext))
                }
                "triggerTestAlarmNow" -> {
                    val groupId = call.argument<String>("doseGroupId") ?: "test_group"
                    val delaySec = (call.argument<Number>("delaySeconds")?.toInt() ?: 5).coerceIn(2, 60)
                    val testSlot = DirectBootAlarmSlot(
                        doseGroupId = groupId,
                        requestCode = 999_001,
                        triggerUtcMs = System.currentTimeMillis() + delaySec * 1000L,
                        repeatMinutes = 5,
                    )
                    val existing = DirectBootAlarmStore.loadSlots(applicationContext)
                        .filterNot { it.requestCode == 999_001 }
                    val res = NativeAlarmScheduler.syncAllAlarms(
                        applicationContext,
                        existing + testSlot,
                        appliedVersion = 1,
                    )
                    result.success(res)
                }
                "showCaregiverAlertNotification" -> {
                    val notifId = (call.argument<Number>("id")?.toInt())
                        ?: (System.currentTimeMillis() % 100_000).toInt()
                    val title = call.argument<String>("title") ?: "NeuroCare Companion"
                    val body = call.argument<String>("body") ?: ""
                    AlarmNotificationHelper.showCaregiverNotification(
                        applicationContext,
                        notifId,
                        title,
                        body,
                    )
                    result.success(true)
                }
                "canRequestPackageInstalls" -> {
                    result.success(packageManager.canRequestPackageInstalls())
                }
                "openInstallUnknownAppsSettings" -> {
                    val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
                        data = Uri.parse("package:$packageName")
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    try {
                        startActivity(intent)
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "installDownloadedApk" -> {
                    val filePath = call.argument<String>("filePath")
                    if (filePath.isNullOrEmpty()) {
                        result.error("INVALID_PATH", "Thiếu đường dẫn tệp APK.", null)
                        return@setMethodCallHandler
                    }
                    val apkFile = File(filePath)
                    if (!apkFile.exists()) {
                        result.error("FILE_NOT_FOUND", "Không tìm thấy tệp APK đã tải.", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val contentUri = FileProvider.getUriForFile(
                            this,
                            "$packageName.fileprovider",
                            apkFile,
                        )
                        val installIntent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(contentUri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(installIntent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("INSTALL_ERROR", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.neurocare.companion/alarm_events",
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
                AlarmEventBus.listener = { payload -> emitToFlutter(payload) }
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
                AlarmEventBus.listener = null
            }
        })
    }

    private fun emitToFlutter(payload: Map<String, Any>) {
        mainHandler.post {
            eventSink?.success(payload)
        }
    }
}
