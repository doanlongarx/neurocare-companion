import 'dart:async';
import 'dart:convert';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:uuid/uuid.dart';
import '../../core/models/models.dart';
import '../../native_bridge/alarm_engine_bridge.dart';
import '../local/encrypted_local_db.dart';
import '../remote/api_client.dart';

/// Orchestrates Patient Device local-first safety:
/// - Scenario 5: Reports native clock/timezone anomalies & updates server UTC monotonic anchor.
/// - Scenario 8: Flushes idempotent sync_outbox automatically when network reconnects.
/// - Scenario 9: Pulls schedule snapshot on reconnect & onResume, caches pill photos + voice audio
///   into filesDir, reschedules Native AlarmManager, and ONLY THEN sends schedule-ack!
class PatientSyncCoordinator {
  final EncryptedLocalDb localDb;
  final NeuroCareApiClient api;
  final AlarmEngineBridge alarmBridge;
  final _uuid = const Uuid();

  StreamSubscription<List<ConnectivityResult>>? _connSub;
  bool _syncing = false;
  SystemHealthSnapshot? lastHealth;

  PatientSyncCoordinator({
    required this.localDb,
    required this.api,
    required this.alarmBridge,
  });

  void startListening() {
    _connSub?.cancel();
    _connSub = Connectivity().onConnectivityChanged.listen((results) {
      if (results.any((r) => r != ConnectivityResult.none)) {
        unawaited(syncNow(reason: 'NETWORK_RECONNECTED'));
      }
    });
  }

  void dispose() {
    _connSub?.cancel();
  }

  /// Runs on app launch, onResume, network reconnect, or manual sync.
  /// Always safe to call while offline — never throws uncaught errors.
  Future<void> syncNow({String reason = 'MANUAL'}) async {
    if (_syncing) return;
    _syncing = true;
    try {
      // 1. Always audit OS alarm/full-screen/battery permissions locally
      final health = await alarmBridge.checkSystemHealth();
      lastHealth = health;
      final prevHealthJson = await localDb.getKv('last_reported_health_json');
      final curHealthJson = jsonEncode(health.toPermissionPayload());
      if (prevHealthJson != curHealthJson) {
        await localDb.enqueueOutboxEvent(_uuid.v4(), {
          'clientEventId': _uuid.v4(),
          'eventType': 'PERMISSION_HEALTH_UPDATE',
          'permissionHealth': health.toPermissionPayload(),
        });
        await localDb.setKv('last_reported_health_json', curHealthJson);
      }

      // 2. Check if Native TimeChangeReceiver / BootReceiver flagged a clock anomaly (Scenario 5)
      final pendingAnomaly = await alarmBridge.consumePendingClockAnomaly();
      if (pendingAnomaly != null) {
        final eid = _uuid.v4();
        await localDb.enqueueOutboxEvent(eid, {
          'clientEventId': eid,
          'eventType': 'CLOCK_ANOMALY_REPORT',
          ...pendingAnomaly,
        });
      }

      if (!await api.isPatientDevicePaired()) return;

      // 3. Flush idempotent offline outbox first (Scenario 8)
      await _flushOutbox();

      // 4. Reconcile schedule_version & download snapshot (Scenario 9)
      await _pullAndApplyScheduleSnapshot(health);
    } catch (_) {
      // Offline / server down: Patient local alarms & SQLCipher continue uninterrupted (Scenario 7)
    } finally {
      _syncing = false;
    }
  }

  Future<void> _flushOutbox() async {
    final pendingRows = await localDb.getPendingOutbox();
    if (pendingRows.isEmpty) return;

    final events = pendingRows
        .map((r) => jsonDecode(r['payload_json'] as String) as Map<String, dynamic>)
        .toList();
    final res = await api.syncPatientOutbox(events);
    final serverUtcMs = (res['serverUtcMs'] as num?)?.toInt();
    if (serverUtcMs != null) {
      await alarmBridge.updateClockAnchor(serverUtcMs);
    }
    final ids = pendingRows.map((r) => r['client_event_id'] as String).toList();
    await localDb.markOutboxProcessed(ids);
  }

  Future<void> _pullAndApplyScheduleSnapshot(SystemHealthSnapshot health) async {
    final snap = await api.getPatientDeviceSnapshot();
    final serverUtcMs = (snap['serverUtcMs'] as num?)?.toInt();
    final patient = snap['patient'] as Map<String, dynamic>?;
    if (patient == null) return;

    final patientId = patient['id'] as String;
    final serverVersion = (patient['schedule_version'] as num?)?.toInt() ?? 1;
    final groups = (snap['groups'] as List<dynamic>? ?? []);
    final upcomingDoses = (snap['upcomingDoses'] as List<dynamic>? ?? []);

    // Step 1: Persist atomically to SQLCipher DB (preserving offline locks)
    await localDb.saveScheduleSnapshot(
      patientJson: patient,
      groupsJson: groups,
      upcomingDosesJson: upcomingDoses,
    );

    // Step 2: Cache real pill photos, pack photos & caregiver voice files in app-private filesDir
    for (final g in groups.cast<Map<String, dynamic>>()) {
      final groupId = g['id'] as String;
      final voiceKey = g['voice_recording_key'] as String?;
      if (voiceKey != null && voiceKey.isNotEmpty) {
        final cached = await localDb.mediaStore.existingVoicePathForGroup(groupId);
        if (cached == null) {
          final bytes = await api.downloadMediaAsPatientDevice(patientId, voiceKey);
          if (bytes != null) {
            await localDb.mediaStore.saveVoiceForGroup(groupId, bytes);
          }
        }
      }
      for (final it in (g['items'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>()) {
        for (final mediaField in ['current_pill_photo_key', 'current_pack_photo_key']) {
          final key = it[mediaField] as String?;
          if (key != null && key.isNotEmpty) {
            final exists = await localDb.mediaStore.existingPillPhotoPath(key);
            if (exists == null) {
              final bytes = await api.downloadMediaAsPatientDevice(patientId, key);
              if (bytes != null) {
                await localDb.mediaStore.savePillPhotoBytes(key, bytes);
              }
            }
          }
        }
      }
    }

    // Step 3: Update monotonic clock anchor only when not in CLOCK_REVIEW_REQUIRED
    if (serverUtcMs != null && !health.clockReviewRequired) {
      await alarmBridge.updateClockAnchor(serverUtcMs);
    }

    // Step 4: Register Native Android/iOS alarms for all upcoming unconfirmed slots
    final doses = await localDb.loadLocalDoses();
    final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final alarmSlots = <NativeAlarmSlotPayload>[];
    for (final d in doses) {
      if (d.allConfirmed) continue;
      final triggerMs = d.scheduledAtUtc.millisecondsSinceEpoch;
      if (triggerMs <= nowMs - 60000) continue;
      alarmSlots.add(
        NativeAlarmSlotPayload(
          doseGroupId: d.id,
          requestCode: d.id.hashCode & 0x7FFFFFFF,
          triggerUtcMs: triggerMs,
        ),
      );
    }

    final nativeRes = await alarmBridge.syncAllAlarms(
      alarmSlots,
      appliedVersion: serverVersion,
    );
    final scheduledCount = (nativeRes['scheduledCount'] as num?)?.toInt() ?? 0;

    // Step 5 (Scenario 9 Gate): ONLY send schedule-ack AFTER SQLite + Media Cache + Native Alarm succeeded!
    final needsApply = (snap['needsApply'] as bool?) ?? false;
    final lastAcked = int.tryParse((await localDb.getKv('last_acked_version')) ?? '0') ?? 0;
    if (needsApply || lastAcked < serverVersion) {
      await api.ackPatientSchedule({
        'appliedVersion': serverVersion,
        'alarmCount': scheduledCount,
        'timezoneId': health.currentTimezoneId,
        'permissionHealth': health.toPermissionPayload(),
      });
      await localDb.setKv('last_acked_version', '$serverVersion');
    }
  }
}
