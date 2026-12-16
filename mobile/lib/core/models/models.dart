class AccessibilityConfig {
  final String gestureType; // SINGLE_TAP | HOLD | SWIPE
  final int holdDurationMs; // 300..1500
  final String fontScaleLevel; // LARGE | EXTRA_LARGE | MAX
  final bool sundowningEnabled;
  final String sundowningStart;
  final String sundowningEnd;
  final bool hapticEnabled;
  final bool stepByStepMultiPill;

  const AccessibilityConfig({
    this.gestureType = 'HOLD',
    this.holdDurationMs = 800,
    this.fontScaleLevel = 'LARGE',
    this.sundowningEnabled = true,
    this.sundowningStart = '16:30',
    this.sundowningEnd = '06:00',
    this.hapticEnabled = true,
    this.stepByStepMultiPill = false,
  });

  factory AccessibilityConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const AccessibilityConfig();
    return AccessibilityConfig(
      gestureType: (json['gestureType'] as String?) ?? 'HOLD',
      holdDurationMs: ((json['holdDurationMs'] as num?)?.toInt() ?? 800).clamp(300, 1500),
      fontScaleLevel: (json['fontScaleLevel'] as String?) ?? 'LARGE',
      sundowningEnabled: (json['sundowningEnabled'] as bool?) ?? true,
      sundowningStart: (json['sundowningStart'] as String?) ?? '16:30',
      sundowningEnd: (json['sundowningEnd'] as String?) ?? '06:00',
      hapticEnabled: (json['hapticEnabled'] as bool?) ?? true,
      stepByStepMultiPill: (json['stepByStepMultiPill'] as bool?) ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
        'gestureType': gestureType,
        'holdDurationMs': holdDurationMs,
        'fontScaleLevel': fontScaleLevel,
        'sundowningEnabled': sundowningEnabled,
        'sundowningStart': sundowningStart,
        'sundowningEnd': sundowningEnd,
        'hapticEnabled': hapticEnabled,
        'stepByStepMultiPill': stepByStepMultiPill,
      };
}

class SystemHealthSnapshot {
  final String platform;
  final int apiLevel;
  final String osVersion;
  final String manufacturer;
  final String model;
  final bool exactAlarmGranted;
  final bool fullScreenIntentGranted;
  final bool notificationsGranted;
  final bool batteryOptimizationIgnored;
  final String alarmKitStatus;
  final String iosLimitationWarning;
  final bool autoTimeEnabled;
  final bool autoTimeZoneEnabled;
  final String currentTimezoneId;
  final int utcOffsetMin;
  final bool clockReviewRequired;
  final String oemBatteryGuide;

  const SystemHealthSnapshot({
    required this.platform,
    required this.apiLevel,
    required this.osVersion,
    required this.manufacturer,
    required this.model,
    required this.exactAlarmGranted,
    required this.fullScreenIntentGranted,
    required this.notificationsGranted,
    required this.batteryOptimizationIgnored,
    required this.alarmKitStatus,
    required this.iosLimitationWarning,
    required this.autoTimeEnabled,
    required this.autoTimeZoneEnabled,
    required this.currentTimezoneId,
    required this.utcOffsetMin,
    required this.clockReviewRequired,
    required this.oemBatteryGuide,
  });

  bool get isFullyHealthy =>
      exactAlarmGranted &&
      fullScreenIntentGranted &&
      notificationsGranted &&
      batteryOptimizationIgnored;

  factory SystemHealthSnapshot.fromMap(Map<dynamic, dynamic> m) {
    return SystemHealthSnapshot(
      platform: (m['platform'] as String?) ?? 'ANDROID',
      apiLevel: (m['apiLevel'] as num?)?.toInt() ?? 28,
      osVersion: (m['osVersion'] as String?) ?? 'unknown',
      manufacturer: (m['manufacturer'] as String?) ?? 'unknown',
      model: (m['model'] as String?) ?? 'Android',
      exactAlarmGranted: (m['exactAlarmGranted'] as bool?) ?? false,
      fullScreenIntentGranted: (m['fullScreenIntentGranted'] as bool?) ?? false,
      notificationsGranted: (m['notificationsGranted'] as bool?) ?? false,
      batteryOptimizationIgnored:
          (m['batteryOptimizationIgnored'] as bool?) ?? false,
      alarmKitStatus: (m['alarmKitStatus'] as String?) ?? '',
      iosLimitationWarning: (m['iosLimitationWarning'] as String?) ?? '',
      autoTimeEnabled: (m['autoTimeEnabled'] as bool?) ?? true,
      autoTimeZoneEnabled: (m['autoTimeZoneEnabled'] as bool?) ?? true,
      currentTimezoneId:
          (m['currentTimezoneId'] as String?) ?? 'Asia/Ho_Chi_Minh',
      utcOffsetMin: (m['utcOffsetMin'] as num?)?.toInt() ?? 420,
      clockReviewRequired: (m['clockReviewRequired'] as bool?) ?? false,
      oemBatteryGuide: (m['oemBatteryGuide'] as String?) ?? '',
    );
  }

  Map<String, dynamic> toPermissionPayload() => {
        'exactAlarmGranted': exactAlarmGranted,
        'fullScreenIntentGranted': fullScreenIntentGranted,
        'notificationsGranted': notificationsGranted,
        'batteryOptimizationIgnored': batteryOptimizationIgnored,
        'osVersion': osVersion,
        'manufacturer': manufacturer,
      };
}

class LocalDoseItem {
  final String id;
  final String doseInstanceId;
  final String medicationId;
  final String medicationName;
  final String dosageStrength;
  final double expectedQty;
  final String status; // PENDING | CONFIRMED_BY_PATIENT | CONFIRMED_BY_CAREGIVER | TAKEN_LATE | MISSED | SKIPPED_PER_DOCTOR
  final DateTime? actualTakenAtUtc;
  final bool isLockedForPatient;
  final String? pillPhotoKey;
  final String? packPhotoKey;
  final String? localPillPhotoPath;
  final String? localPackPhotoPath;
  final String mealRuleType;
  final int mealOffsetMinutes;
  final String? missedDoseDoctorInstruction;
  final DateTime? appearanceChangedAt;
  final String? manufacturerBatchNote;

  const LocalDoseItem({
    required this.id,
    required this.doseInstanceId,
    required this.medicationId,
    required this.medicationName,
    required this.dosageStrength,
    required this.expectedQty,
    required this.status,
    required this.actualTakenAtUtc,
    required this.isLockedForPatient,
    this.pillPhotoKey,
    this.packPhotoKey,
    this.localPillPhotoPath,
    this.localPackPhotoPath,
    this.mealRuleType = 'NONE',
    this.mealOffsetMinutes = 0,
    this.missedDoseDoctorInstruction,
    this.appearanceChangedAt,
    this.manufacturerBatchNote,
  });

  bool get isRecentlyChangedAppearance {
    if (appearanceChangedAt == null) return false;
    return DateTime.now().toUtc().difference(appearanceChangedAt!).inDays <= 7;
  }

  bool get isConfirmed =>
      status == 'CONFIRMED_BY_PATIENT' ||
      status == 'CONFIRMED_BY_CAREGIVER' ||
      status == 'TAKEN_LATE' ||
      status == 'SKIPPED_PER_DOCTOR';

  LocalDoseItem copyWith({
    String? status,
    DateTime? actualTakenAtUtc,
    bool? isLockedForPatient,
    String? localPillPhotoPath,
    String? localPackPhotoPath,
  }) {
    return LocalDoseItem(
      id: id,
      doseInstanceId: doseInstanceId,
      medicationId: medicationId,
      medicationName: medicationName,
      dosageStrength: dosageStrength,
      expectedQty: expectedQty,
      status: status ?? this.status,
      actualTakenAtUtc: actualTakenAtUtc ?? this.actualTakenAtUtc,
      isLockedForPatient: isLockedForPatient ?? this.isLockedForPatient,
      pillPhotoKey: pillPhotoKey,
      packPhotoKey: packPhotoKey,
      localPillPhotoPath: localPillPhotoPath ?? this.localPillPhotoPath,
      localPackPhotoPath: localPackPhotoPath ?? this.localPackPhotoPath,
      mealRuleType: mealRuleType,
      mealOffsetMinutes: mealOffsetMinutes,
      missedDoseDoctorInstruction: missedDoseDoctorInstruction,
      appearanceChangedAt: appearanceChangedAt,
      manufacturerBatchNote: manufacturerBatchNote,
    );
  }
}

class LocalDoseInstance {
  final String id;
  final String scheduleGroupId;
  final String slotLabel;
  final DateTime scheduledAtUtc;
  final DateTime lateCutoffAtUtc;
  final String aggregateStatus;
  final String? voiceRecordingKey;
  final String? localVoicePath;
  final List<LocalDoseItem> items;

  const LocalDoseInstance({
    required this.id,
    required this.scheduleGroupId,
    required this.slotLabel,
    required this.scheduledAtUtc,
    required this.lateCutoffAtUtc,
    required this.aggregateStatus,
    this.voiceRecordingKey,
    this.localVoicePath,
    required this.items,
  });

  bool get isOverdueLate =>
      DateTime.now().toUtc().isAfter(lateCutoffAtUtc) &&
      items.any((i) => !i.isConfirmed);

  bool get allConfirmed => items.isNotEmpty && items.every((i) => i.isConfirmed);
}
