import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:local_auth/local_auth.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';
import '../../core/i18n/app_strings.dart';
import '../../core/models/models.dart';
import '../../core/theme/neuro_theme.dart';
import '../../core/widgets/time_orientation_bar.dart';
import '../../data/local/encrypted_local_db.dart';
import '../../data/remote/api_client.dart';
import '../../data/sync/patient_sync_coordinator.dart';
import '../../native_bridge/alarm_engine_bridge.dart';
import 'local_caregiver_panel.dart';
import 'medication_alert_screen.dart';

/// Ultra-minimal locked Patient Mode Home (WCAG 2.2 AAA):
/// - Zero deep menus, zero pop-ups, zero ads, max 1-2 clear primary actions
/// - Auto Daylight / Sundowning Evening warm theme
/// - Hidden 3-second hold Caregiver PIN / Biometric gate
/// - Reconciles schedule_version on launch, onResume, and network reconnect (Scenario 9)
class PatientHomeScreen extends StatefulWidget {
  final EncryptedLocalDb localDb;
  final NeuroCareApiClient api;
  final AlarmEngineBridge alarmBridge;
  final PatientSyncCoordinator syncCoordinator;
  final VoidCallback onResetRole;

  const PatientHomeScreen({
    super.key,
    required this.localDb,
    required this.api,
    required this.alarmBridge,
    required this.syncCoordinator,
    required this.onResetRole,
  });

  @override
  State<PatientHomeScreen> createState() => _PatientHomeScreenState();
}

class _PatientHomeScreenState extends State<PatientHomeScreen>
    with WidgetsBindingObserver {
  final _uuid = const Uuid();
  final _localAuth = LocalAuthentication();

  List<LocalDoseInstance> _doses = [];
  AccessibilityConfig _accessibility = const AccessibilityConfig();
  String _clinicalProfile = 'COMBINED';
  String _confirmationPolicy = 'PATIENT_SELF';
  List<Map<String, dynamic>> _emergencyContacts = [];
  SystemHealthSnapshot? _health;
  int _pendingOutbox = 0;
  StreamSubscription<Map<String, dynamic>>? _alarmEventSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.syncCoordinator.startListening();
    _alarmEventSub = widget.alarmBridge.events.listen(_handleNativeEvent);
    _refreshAll(syncServer: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _alarmEventSub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Mandatory onResume permission check + schedule_version reconciliation (Scenario 9)
      _refreshAll(syncServer: true);
    }
  }

  void _handleNativeEvent(Map<String, dynamic> ev) {
    final type = ev['type'] as String? ?? '';
    if (type == 'ALARM_TRIGGERED' || type == 'ALARM_OPENED') {
      final groupId = ev['doseGroupId'] as String?;
      if (groupId != null && groupId.isNotEmpty) {
        _openDoseById(groupId);
      }
    } else if (type == 'PERMISSION_REVOKED' ||
        type == 'PERMISSION_RESTORED' ||
        type == 'TIMEZONE_CHANGED' ||
        type == 'CLOCK_MANUALLY_CHANGED') {
      _refreshAll(syncServer: true);
    }
  }

  Future<void> _refreshAll({bool syncServer = false}) async {
    if (syncServer) {
      await widget.syncCoordinator.syncNow(reason: 'PATIENT_HOME_RESUME');
    }
    final health = await widget.alarmBridge.checkSystemHealth();
    final doses = await widget.localDb.loadLocalDoses();
    final outboxCount = await widget.localDb.pendingOutboxCount();
    final rawProfile = await widget.localDb.getKv('patient_profile_json');

    AccessibilityConfig acc = const AccessibilityConfig();
    String clin = 'COMBINED';
    String policy = 'PATIENT_SELF';
    List<Map<String, dynamic>> contacts = [];

    if (rawProfile != null) {
      final pMap = jsonDecode(rawProfile) as Map<String, dynamic>;
      acc = AccessibilityConfig.fromJson(
        pMap['accessibility_config_json'] as Map<String, dynamic>?,
      );
      clin = (pMap['clinical_profile'] as String?) ?? 'COMBINED';
      policy = (pMap['confirmation_policy'] as String?) ?? 'PATIENT_SELF';
      contacts = ((pMap['emergency_contacts_json'] as List<dynamic>?) ?? [])
          .cast<Map<String, dynamic>>();
    }

    if (mounted) {
      setState(() {
        _health = health;
        _doses = doses;
        _pendingOutbox = outboxCount;
        _accessibility = acc;
        _clinicalProfile = clin;
        _confirmationPolicy = policy;
        _emergencyContacts = contacts;
      });
    }

    // Check if app was opened by a ringing full-screen native alarm
    final pendingGroup = await widget.alarmBridge.consumePendingTriggerGroup();
    if (pendingGroup != null && pendingGroup.isNotEmpty && mounted) {
      _openDoseById(pendingGroup);
    }
  }

  void _openDoseById(String doseId) {
    final target = _doses.where((d) => d.id == doseId).firstOrNull ?? _pickPrimaryDose();
    if (target == null || !mounted) return;
    _openDoseScreen(target);
  }

  void _openDoseScreen(LocalDoseInstance dose) {
    final palette = _activePalette();
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MedicationAlertScreen(
          dose: dose,
          accessibility: _accessibility,
          confirmationPolicy: _confirmationPolicy,
          emergencyContacts: _emergencyContacts,
          palette: palette,
          localDb: widget.localDb,
          syncCoordinator: widget.syncCoordinator,
          alarmBridge: widget.alarmBridge,
          onUpdated: () => _refreshAll(syncServer: false),
        ),
      ),
    );
  }

  LocalDoseInstance? _pickPrimaryDose() {
    if (_doses.isEmpty) return null;
    // Prefer earliest unconfirmed dose, else most recently confirmed today
    final unconfirmed = _doses.where((d) => !d.allConfirmed).toList();
    if (unconfirmed.isNotEmpty) return unconfirmed.first;
    return _doses.first;
  }

  LocalDoseInstance? _pickNextAfter(LocalDoseInstance current) {
    final idx = _doses.indexWhere((d) => d.id == current.id);
    if (idx >= 0 && idx + 1 < _doses.length) {
      return _doses[idx + 1];
    }
    return null;
  }

  NeuroPalette _activePalette() {
    final useDark = NeuroPalette.shouldUseSundowning(
      DateTime.now(),
      enabled: _accessibility.sundowningEnabled,
      startHhmm: _accessibility.sundowningStart,
      endHhmm: _accessibility.sundowningEnd,
    );
    return useDark ? NeuroPalette.sundowning : NeuroPalette.daylight;
  }

  Future<void> _openLocalCaregiverGate() async {
    // Try biometric first if available, else Local Caregiver PIN modal
    var unlocked = false;
    try {
      final canBio = await _localAuth.canCheckBiometrics;
      if (canBio) {
        unlocked = await _localAuth.authenticate(
          localizedReason: 'Xác thực để mở Chế độ Người chăm sóc cục bộ',
          options: const AuthenticationOptions(biometricOnly: false),
        );
      }
    } catch (_) {}

    if (!unlocked && mounted) {
      final pinCtrl = TextEditingController();
      String? err;
      unlocked = await showDialog<bool>(
            context: context,
            builder: (ctx) => StatefulBuilder(
              builder: (ctx, setDlg) => AlertDialog(
                title: const Text('Mở khóa Chế độ Người chăm sóc'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: pinCtrl,
                      keyboardType: TextInputType.number,
                      obscureText: true,
                      maxLength: 6,
                      decoration: InputDecoration(
                        labelText: 'Nhập mã PIN cục bộ',
                        errorText: err,
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Hủy'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      final ok = await widget.localDb.verifyLocalCaregiverPin(pinCtrl.text.trim());
                      if (ok) {
                        if (ctx.mounted) Navigator.pop(ctx, true);
                      } else {
                        setDlg(() => err = 'Mã PIN không đúng.');
                      }
                    },
                    child: const Text('Mở khóa'),
                  ),
                ],
              ),
            ),
          ) ??
          false;
    }

    if (unlocked && mounted) {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => LocalCaregiverPanel(
            localDb: widget.localDb,
            api: widget.api,
            alarmBridge: widget.alarmBridge,
            syncCoordinator: widget.syncCoordinator,
            doses: _doses,
            onResetRole: widget.onResetRole,
          ),
        ),
      );
      _refreshAll(syncServer: true);
    }
  }

  Future<void> _logSymptom1Tap(String category, String stateCode, String labelVi) async {
    await widget.localDb.saveLocalSymptom(
      clientEventId: _uuid.v4(),
      category: category,
      stateCode: stateCode,
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Đã ghi nhận trạng thái: $labelVi', style: const TextStyle(fontSize: 18)),
        ),
      );
    }
    _refreshAll(syncServer: true);
  }

  Future<void> _callPrimaryCaregiver() async {
    String? phone;
    for (final c in _emergencyContacts) {
      if (c['type'] == 'CAREGIVER' && (c['phone'] as String?)?.isNotEmpty == true) {
        phone = c['phone'] as String;
        break;
      }
    }
    phone ??= '115';
    final uri = Uri(scheme: 'tel', path: phone);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    }
  }

  String _hhmm(DateTime utc) {
    final l = utc.toLocal();
    return '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final p = _activePalette();
    final primaryDose = _pickPrimaryDose();
    final nextDose = primaryDose != null ? _pickNextAfter(primaryDose) : null;
    final health = _health;

    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: p.canvas,
        body: SafeArea(
          child: RefreshIndicator(
            onRefresh: () => _refreshAll(syncServer: true),
            child: ListView(
              padding: const EdgeInsets.all(18),
              children: [
                TimeOrientationBar(
                  palette: p,
                  onLongPressCaregiverGate: _openLocalCaregiverGate,
                ),
                const SizedBox(height: 18),

                // Permission / iOS OS limitation warning banner
                if (health != null && (!health.isFullyHealthy || health.iosLimitationWarning.isNotEmpty))
                  Container(
                    margin: const EdgeInsets.only(bottom: 18),
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: p.cautionBg,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: p.cautionBorder, width: 2),
                    ),
                    child: Text(
                      health.iosLimitationWarning.isNotEmpty
                          ? health.iosLimitationWarning
                          : 'Thiếu quyền chuông báo. Người nhà giữ biểu tượng ổ khóa 3 giây để bật.',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: p.cautionFg),
                    ),
                  ),

                // Primary Dose Status Card
                if (primaryDose == null)
                  Container(
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: p.surface,
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: p.border, width: 2),
                    ),
                    child: Column(
                      children: [
                        Icon(Icons.medication_liquid_rounded, size: 64, color: p.ctaPrimaryBg),
                        const SizedBox(height: 12),
                        Text(
                          'Chưa có cữ thuốc nào',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: p.inkPrimary),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Kéo xuống để tải lịch mới',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 18, color: p.inkSecondary),
                        ),
                      ],
                    ),
                  )
                else if (primaryDose.allConfirmed)
                  // LOCKED CONFIRMED STATE — ZERO UNDO FOR PATIENT (Scenario 2)
                  Container(
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: p.confirmedBg,
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: p.confirmedBorder, width: 3),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.check_circle_rounded, size: 48, color: p.confirmedFg),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Text(
                                'Đã uống xong',
                                style: TextStyle(
                                  fontSize: 30,
                                  fontWeight: FontWeight.w900,
                                  color: p.confirmedFg,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '${primaryDose.slotLabel} • Lúc ${primaryDose.items.first.actualTakenAtUtc != null ? _hhmm(primaryDose.items.first.actualTakenAtUtc!) : _hhmm(primaryDose.scheduledAtUtc)}'
                          '${nextDose != null ? '\nLần sau: ${_hhmm(nextDose.scheduledAtUtc)}' : ''}',
                          style: TextStyle(fontSize: 23, fontWeight: FontWeight.w700, color: p.confirmedFg, height: 1.4),
                        ),
                      ],
                    ),
                  )
                else
                  // ACTIVE / PENDING / OVERDUE DOSE CARD (Ceramic Porcelain Elevation)
                  Container(
                    padding: const EdgeInsets.all(22),
                    decoration: BoxDecoration(
                      color: primaryDose.isOverdueLate ? p.cautionBg : p.surface,
                      borderRadius: BorderRadius.circular(28),
                      border: Border.all(
                        color: primaryDose.isOverdueLate ? p.cautionBorder : p.border,
                        width: primaryDose.isOverdueLate ? 2.5 : 1.25,
                      ),
                      boxShadow: p.softCardShadows,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          primaryDose.isOverdueLate
                              ? 'Quá giờ • ${primaryDose.slotLabel}'
                              : '${primaryDose.slotLabel} • ${_hhmm(primaryDose.scheduledAtUtc)}',
                          style: TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.w900,
                            color: primaryDose.isOverdueLate ? p.cautionFg : p.inkPrimary,
                          ),
                        ),
                        const SizedBox(height: 14),
                        // Large visual pill photo thumbnails preview
                        Wrap(
                          spacing: 12,
                          runSpacing: 12,
                          children: primaryDose.items.map((it) {
                            return Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: it.isConfirmed ? p.confirmedBg : p.halo,
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(color: p.border, width: 1.5),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (it.localPillPhotoPath != null &&
                                      File(it.localPillPhotoPath!).existsSync())
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(14),
                                      child: Image.file(
                                        File(it.localPillPhotoPath!),
                                        width: 64,
                                        height: 64,
                                        fit: BoxFit.cover,
                                      ),
                                    )
                                  else
                                    Container(
                                      width: 56,
                                      height: 56,
                                      decoration: BoxDecoration(
                                        color: p.surface,
                                        borderRadius: BorderRadius.circular(14),
                                      ),
                                      child: Icon(Icons.medication_rounded, size: 32, color: p.inkPrimary),
                                    ),
                                  const SizedBox(width: 12),
                                  Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        it.medicationName,
                                        style: TextStyle(
                                          fontSize: 20,
                                          fontWeight: FontWeight.w800,
                                          color: p.inkPrimary,
                                        ),
                                      ),
                                      Text(
                                        AppCopy.formatPillQty(it.expectedQty),
                                        style: TextStyle(
                                          fontSize: 18,
                                          fontWeight: FontWeight.w700,
                                          color: p.accentSage,
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            );
                          }).toList(),
                        ),
                        const SizedBox(height: 20),
                        SizedBox(
                          width: double.infinity,
                          height: NeuroTypography.minPrimaryActionHeight,
                          child: ElevatedButton.icon(
                            onPressed: () => _openDoseScreen(primaryDose),
                            icon: const Icon(Icons.medication_rounded, size: 34),
                            label: Text(
                              primaryDose.isOverdueLate ? 'Xem hướng dẫn' : 'Xem thuốc & Uống',
                              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                const SizedBox(height: 24),

                // Visual 1-Tap Mood / Motor Check-In (1-2 natural Vietnamese words + icon)
                Text(
                  'Hôm nay thấy sao?',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: p.inkPrimary),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    if (_clinicalProfile == 'PD' || _clinicalProfile == 'COMBINED') ...[
                      _symptomButton(p, '😊 Khỏe', () => _logSymptom1Tap('PD_MOTOR', 'ON', 'Khỏe (ON)')),
                      _symptomButton(p, '🧍 Cứng', () => _logSymptom1Tap('PD_MOTOR', 'OFF', 'Cứng người (OFF)')),
                      _symptomButton(p, '🌀 Run nhiều', () => _logSymptom1Tap('PD_MOTOR', 'DYSKINESIA', 'Loạn động / Run')),
                    ],
                    if (_clinicalProfile == 'AD' || _clinicalProfile == 'COMBINED') ...[
                      _symptomButton(p, '😌 Dễ chịu', () => _logSymptom1Tap('AD_BEHAVIOR_SLEEP', 'CALM', 'Dễ chịu')),
                      _symptomButton(p, '😟 Bồn chồn', () => _logSymptom1Tap('AD_BEHAVIOR_SLEEP', 'RESTLESS_SUNDOWNING', 'Bồn chồn')),
                      _symptomButton(p, '😴 Khó ngủ', () => _logSymptom1Tap('AD_BEHAVIOR_SLEEP', 'POOR_SLEEP', 'Khó ngủ')),
                    ],
                  ],
                ),

                const SizedBox(height: 22),

                // Giant Quick-Call Family button (>= 84dp height)
                SizedBox(
                  width: double.infinity,
                  height: NeuroTypography.minPrimaryActionHeight,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      side: BorderSide(color: p.ctaPrimaryBg, width: 2.5),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
                    ),
                    onPressed: _callPrimaryCaregiver,
                    icon: Icon(Icons.phone_rounded, size: 34, color: p.ctaPrimaryBg),
                    label: Text(
                      'Gọi người nhà',
                      style: TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: p.ctaPrimaryBg),
                    ),
                  ),
                ),

                if (_pendingOutbox > 0) ...[
                  const SizedBox(height: 12),
                  Text(
                    'Chờ đồng bộ $_pendingOutbox mục khi có mạng',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 15, color: p.inkSecondary),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _symptomButton(NeuroPalette p, String label, VoidCallback onTap) {
    return SizedBox(
      height: 72,
      child: OutlinedButton(
        style: OutlinedButton.styleFrom(
          backgroundColor: p.surface,
          side: BorderSide(color: p.border, width: 2),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          padding: const EdgeInsets.symmetric(horizontal: 18),
        ),
        onPressed: onTap,
        child: Text(
          label,
          style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: p.inkPrimary),
        ),
      ),
    );
  }
}
