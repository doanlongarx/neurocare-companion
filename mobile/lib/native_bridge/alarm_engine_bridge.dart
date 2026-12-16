import 'dart:async';
import 'package:flutter/services.dart';
import '../core/models/models.dart';

class NativeAlarmSlotPayload {
  final String doseGroupId;
  final int requestCode;
  final int triggerUtcMs;
  final int repeatMinutes;

  const NativeAlarmSlotPayload({
    required this.doseGroupId,
    required this.requestCode,
    required this.triggerUtcMs,
    this.repeatMinutes = 10,
  });

  Map<String, dynamic> toMap() => {
        'doseGroupId': doseGroupId,
        'requestCode': requestCode,
        'triggerUtcMs': triggerUtcMs,
        'repeatMinutes': repeatMinutes,
      };
}

class AlarmEngineBridge {
  static const _method = MethodChannel('com.neurocare.companion/alarm_engine');
  static const _events = EventChannel('com.neurocare.companion/alarm_events');

  Stream<Map<String, dynamic>>? _eventStream;

  Stream<Map<String, dynamic>> get events {
    _eventStream ??= _events.receiveBroadcastStream().map((e) {
      if (e is Map) {
        return e.map((k, v) => MapEntry(k.toString(), v));
      }
      return <String, dynamic>{};
    });
    return _eventStream!;
  }

  Future<SystemHealthSnapshot> checkSystemHealth() async {
    try {
      final raw = await _method.invokeMethod<Map<dynamic, dynamic>>('checkSystemHealth');
      if (raw != null) return SystemHealthSnapshot.fromMap(raw);
    } catch (_) {}
    return const SystemHealthSnapshot(
      platform: 'UNKNOWN',
      apiLevel: 28,
      osVersion: 'unknown',
      manufacturer: 'unknown',
      model: 'Device',
      exactAlarmGranted: false,
      fullScreenIntentGranted: false,
      notificationsGranted: false,
      batteryOptimizationIgnored: false,
      alarmKitStatus: '',
      iosLimitationWarning: '',
      autoTimeEnabled: true,
      autoTimeZoneEnabled: true,
      currentTimezoneId: 'Asia/Ho_Chi_Minh',
      utcOffsetMin: 420,
      clockReviewRequired: false,
      oemBatteryGuide: '',
    );
  }

  Future<bool> requestPermission(String type) async {
    try {
      return await _method.invokeMethod<bool>('requestPermission', {'type': type}) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>> syncAllAlarms(
    List<NativeAlarmSlotPayload> slots, {
    required int appliedVersion,
  }) async {
    final res = await _method.invokeMethod<Map<dynamic, dynamic>>('syncAllAlarms', {
      'appliedVersion': appliedVersion,
      'slots': slots.map((s) => s.toMap()).toList(),
    });
    return (res ?? {}).map((k, v) => MapEntry(k.toString(), v));
  }

  Future<void> cancelDoseGroupAlarm(String doseGroupId) async {
    try {
      await _method.invokeMethod('cancelDoseGroupAlarm', {'doseGroupId': doseGroupId});
    } catch (_) {}
  }

  Future<void> stopRingingAudio() async {
    try {
      await _method.invokeMethod('stopRingingAudio');
    } catch (_) {}
  }

  Future<void> updateClockAnchor(int serverUtcMs) async {
    try {
      await _method.invokeMethod('updateClockAnchor', {'serverUtcMs': serverUtcMs});
    } catch (_) {}
  }

  Future<String?> consumePendingTriggerGroup() async {
    try {
      return await _method.invokeMethod<String?>('consumePendingTriggerGroup');
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> consumePendingClockAnomaly() async {
    try {
      final raw = await _method.invokeMethod<Map<dynamic, dynamic>?>(
        'consumePendingClockAnomaly',
      );
      return raw?.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>> triggerTestAlarmNow({
    required String doseGroupId,
    int delaySeconds = 5,
  }) async {
    final res = await _method.invokeMethod<Map<dynamic, dynamic>>(
      'triggerTestAlarmNow',
      {'doseGroupId': doseGroupId, 'delaySeconds': delaySeconds},
    );
    return (res ?? {}).map((k, v) => MapEntry(k.toString(), v));
  }

  Future<void> showCaregiverAlertNotification({
    required int id,
    required String title,
    required String body,
  }) async {
    try {
      await _method.invokeMethod('showCaregiverAlertNotification', {
        'id': id,
        'title': title,
        'body': body,
      });
    } catch (_) {}
  }

  Future<bool> canRequestPackageInstalls() async {
    try {
      return await _method.invokeMethod<bool>('canRequestPackageInstalls') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openInstallUnknownAppsSettings() async {
    try {
      return await _method.invokeMethod<bool>('openInstallUnknownAppsSettings') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> installDownloadedApk(String filePath) async {
    return await _method.invokeMethod<bool>(
          'installDownloadedApk',
          {'filePath': filePath},
        ) ??
        false;
  }
}
