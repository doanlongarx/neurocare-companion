import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../../core/models/models.dart';
import '../../core/theme/neuro_theme.dart';
import '../../data/local/encrypted_local_db.dart';
import '../../data/remote/api_client.dart';
import '../../data/remote/app_update_service.dart';
import '../../native_bridge/alarm_engine_bridge.dart';
import '../updates/update_dialog.dart';
import 'caregiver_editors.dart';
import 'notification_center_sheet.dart';

/// Independent Caregiver Phone Dashboard covering all Phase 1 workflows:
/// - Scenario 1: Multi-device account, QR/8-char pairing, RBAC, Revocation, Alert Claiming, 409 conflict guard
/// - Scenario 2: Accidental tap Caregiver-Only Override + mandatory reason + Immutable Audit Log Viewer
/// - Scenario 3: Late dose actual time record (no clinical advice)
/// - Scenario 5: Clock / Timezone Anomaly Review Card (Keep Old TZ vs Apply New TZ)
/// - Scenario 6 & 8: Watchdog non-accusatory alerts ("Chưa nhận được xác nhận") + last_seen + Conflict Banner
/// - Scenario 7: Persistent Graceful Degradation Outage Banner when server unreachable
/// - Scenario 9: Explicit Two-Phase Sync status ("Chưa áp dụng" / "Quá hạn" / "Đã áp dụng")
class CaregiverDashboardScreen extends StatefulWidget {
  final EncryptedLocalDb localDb;
  final NeuroCareApiClient api;
  final AlarmEngineBridge alarmBridge;
  final VoidCallback onLogout;

  const CaregiverDashboardScreen({
    super.key,
    required this.localDb,
    required this.api,
    required this.alarmBridge,
    required this.onLogout,
  });

  @override
  State<CaregiverDashboardScreen> createState() => _CaregiverDashboardScreenState();
}

class _CaregiverDashboardScreenState extends State<CaregiverDashboardScreen> {
  int _tabIndex = 0;
  bool _loading = true;
  List<Map<String, dynamic>> _patients = [];
  String? _selectedPatientId;

  // Active patient dashboard state
  Map<String, dynamic>? _scheduleData;
  List<Map<String, dynamic>> _medications = [];
  List<Map<String, dynamic>> _doses = [];
  List<Map<String, dynamic>> _incidents = [];
  List<Map<String, dynamic>> _clockAnomalies = [];
  List<Map<String, dynamic>> _caregivers = [];
  List<Map<String, dynamic>> _notifications = [];
  int _unreadNotifications = 0;
  final Set<String> _notifiedOsIds = {};
  List<Map<String, dynamic>> _auditLogs = [];
  String? _errorBanner;
  Timer? _pollTimer;
  final _updateService = AppUpdateService();
  AppReleaseInfo? _availableRelease;

  @override
  void initState() {
    super.initState();
    widget.api.healthNotifier.addListener(_onHealthChanged);
    widget.api.onMembershipRevoked = _handleRevoked;
    _loadPatientsAndData();
    _checkForAppUpdate(silent: true);
    _pollTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      final pid = _selectedPatientId;
      if (pid != null && mounted) {
        _pollNotificationsQuietly(pid);
      }
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    widget.api.healthNotifier.removeListener(_onHealthChanged);
    super.dispose();
  }

  Future<void> _checkForAppUpdate({bool silent = false}) async {
    final baseUrl = await widget.api.getBaseUrl();
    final info = await _updateService.checkLatestRelease(backendBaseUrl: baseUrl);
    if (!mounted) return;
    if (info.updateAvailable) {
      setState(() => _availableRelease = info);
      if (silent) {
        await widget.alarmBridge.showCaregiverAlertNotification(
          id: 9200,
          title: 'NeuroCare có bản cập nhật mới (${info.tagName})',
          body: 'Mở ứng dụng Người chăm sóc để tải và cài đặt bản cập nhật từ GitHub Releases.',
        );
      }
    }
    if (!silent && mounted) {
      await InAppUpdateDialog.show(
        context: context,
        release: info,
        updateService: _updateService,
        alarmBridge: widget.alarmBridge,
      );
    }
  }

  Future<void> _pollNotificationsQuietly(String patientId) async {
    try {
      final notifMeta = await widget.api.listNotificationsWithMeta(patientId);
      final list = (notifMeta['notifications'] as List<dynamic>? ?? [])
          .cast<Map<String, dynamic>>();
      final unread = (notifMeta['unreadCount'] as num?)?.toInt() ?? 0;

      for (final n in list.where((x) => x['read_at'] == null)) {
        final nid = n['id'] as String;
        if (!_notifiedOsIds.contains(nid)) {
          _notifiedOsIds.add(nid);
          await widget.alarmBridge.showCaregiverAlertNotification(
            id: nid.hashCode & 0x7FFFFFFF,
            title: (n['title'] as String?) ?? 'Cảnh báo NeuroCare',
            body: (n['body'] as String?) ?? '',
          );
        }
      }
      if (mounted) {
        setState(() {
          _notifications = list;
          _unreadNotifications = unread;
        });
      }
    } catch (_) {}
  }

  Future<void> _openNotificationCenter() async {
    final pid = _selectedPatientId;
    if (pid == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => FractionallySizedBox(
        heightFactor: 0.78,
        child: NotificationCenterSheet(
          notifications: _notifications,
          unreadCount: _unreadNotifications,
          onMarkRead: (id) async {
            await widget.api.markNotificationRead(pid, id);
            await _pollNotificationsQuietly(pid);
          },
          onMarkAllRead: () async {
            await widget.api.markAllNotificationsRead(pid);
            await _pollNotificationsQuietly(pid);
          },
        ),
      ),
    );
  }

  void _onHealthChanged() {
    if (mounted) setState(() {});
  }

  void _handleRevoked() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Quyền truy cập hồ sơ bệnh nhân này đã bị Người chăm sóc chính thu hồi.'),
      ),
    );
    _loadPatientsAndData();
  }

  Map<String, dynamic>? get _activePatient {
    for (final p in _patients) {
      if (p['id'] == _selectedPatientId) return p;
    }
    return _patients.firstOrNull;
  }

  bool get _isPrimaryCaregiver => _activePatient?['my_role'] == 'PRIMARY_CAREGIVER';

  Future<void> _loadPatientsAndData() async {
    setState(() {
      _loading = true;
      _errorBanner = null;
    });
    try {
      await widget.api.checkHealth();
      final list = await widget.api.listPatients();
      _patients = list;
      if (_patients.isNotEmpty) {
        if (_selectedPatientId == null ||
            !_patients.any((p) => p['id'] == _selectedPatientId)) {
          _selectedPatientId = _patients.first['id'] as String;
        }
        await _loadPatientDetails(_selectedPatientId!);
      }
    } catch (e) {
      _errorBanner = e.toString();
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadPatientDetails(String patientId) async {
    final results = await Future.wait([
      widget.api.getSchedule(patientId),
      widget.api.listMedications(patientId),
      widget.api.listDoses(patientId),
      widget.api.listIncidents(patientId),
      widget.api.listClockAnomalies(patientId),
      widget.api.listCaregivers(patientId),
      widget.api.listNotificationsWithMeta(patientId),
      widget.api.listAuditLogs(patientId),
    ]);
    if (!mounted) return;
    final notifMeta = results[6] as Map<String, dynamic>;
    final notifList = (notifMeta['notifications'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
    for (final n in notifList) {
      _notifiedOsIds.add(n['id'] as String);
    }
    setState(() {
      _scheduleData = results[0] as Map<String, dynamic>;
      _medications = results[1] as List<Map<String, dynamic>>;
      _doses = results[2] as List<Map<String, dynamic>>;
      _incidents = results[3] as List<Map<String, dynamic>>;
      _clockAnomalies = results[4] as List<Map<String, dynamic>>;
      _caregivers = results[5] as List<Map<String, dynamic>>;
      _notifications = notifList;
      _unreadNotifications = (notifMeta['unreadCount'] as num?)?.toInt() ?? 0;
      _auditLogs = results[7] as List<Map<String, dynamic>>;
    });
  }

  Future<void> _showCreatePatientDialog() async {
    final nameCtrl = TextEditingController();
    final cgPhoneCtrl = TextEditingController();
    final drPhoneCtrl = TextEditingController();
    String clin = 'COMBINED';
    String policy = 'PATIENT_SELF';

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Tạo Hồ sơ Bệnh nhân mới'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Tên hiển thị bệnh nhân (VD: Ba Hùng)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: clin,
                  decoration: const InputDecoration(
                    labelText: 'Hồ sơ bệnh lý thích ứng',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'PD', child: Text('Parkinson (Lọc rung tay mặc định)')),
                    DropdownMenuItem(value: 'AD', child: Text('Alzheimer / Sa sút trí tuệ')),
                    DropdownMenuItem(value: 'COMBINED', child: Text('Kết hợp PD + AD')),
                  ],
                  onChanged: (v) => setDlg(() => clin = v ?? 'COMBINED'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: policy,
                  decoration: const InputDecoration(
                    labelText: 'Chính sách xác nhận uống thuốc',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'PATIENT_SELF', child: Text('Bệnh nhân tự xác nhận')),
                    DropdownMenuItem(
                      value: 'CAREGIVER_ONLY',
                      child: Text('Người chăm sóc trực tiếp xác nhận (AD vừa/nặng)'),
                    ),
                  ],
                  onChanged: (v) => setDlg(() => policy = v ?? 'PATIENT_SELF'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: cgPhoneCtrl,
                  keyboardType: TextInputType.phone,
                  decoration: const InputDecoration(
                    labelText: 'SĐT Người chăm sóc (gọi nhanh từ máy bệnh nhân)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: drPhoneCtrl,
                  keyboardType: TextInputType.phone,
                  decoration: const InputDecoration(
                    labelText: 'SĐT Bác sĩ / Dược sĩ (nút gọi khi quá giờ)',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
            ElevatedButton(
              onPressed: () async {
                if (nameCtrl.text.trim().isEmpty) return;
                final contacts = <Map<String, String>>[
                  if (cgPhoneCtrl.text.trim().isNotEmpty)
                    {'label': 'Người chăm sóc', 'phone': cgPhoneCtrl.text.trim(), 'type': 'CAREGIVER'},
                  if (drPhoneCtrl.text.trim().isNotEmpty)
                    {'label': 'Bác sĩ / Dược sĩ', 'phone': drPhoneCtrl.text.trim(), 'type': 'DOCTOR'},
                  {'label': 'Cấp cứu 115', 'phone': '115', 'type': 'LOCAL_EMERGENCY'},
                ];
                await widget.api.createPatient({
                  'displayName': nameCtrl.text.trim(),
                  'clinicalProfile': clin,
                  'confirmationPolicy': policy,
                  'emergencyContacts': contacts,
                  'pdplConsent': {
                    'policyVersion': '2026.1',
                    'grantorCapacity': 'LEGAL_GUARDIAN_CAREGIVER',
                    'sensitiveHealthDataAccepted': true,
                    'cloudCaregiverSyncAccepted': true,
                    'pushNotificationsAccepted': true,
                  },
                });
                if (ctx.mounted) Navigator.pop(ctx, true);
              },
              child: const Text('Tạo hồ sơ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) await _loadPatientsAndData();
  }

  Future<void> _showJoinByCodeDialog() async {
    final codeCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Tham gia nhóm chăm sóc bằng mã / QR'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            OutlinedButton.icon(
              onPressed: () async {
                final scanned = await Navigator.of(ctx).push<String>(
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      appBar: AppBar(title: const Text('Quét mã QR mời chăm sóc')),
                      body: MobileScanner(
                        onDetect: (cap) {
                          final v = cap.barcodes.firstOrNull?.rawValue;
                          if (v != null && v.isNotEmpty) Navigator.of(ctx).pop(v);
                        },
                      ),
                    ),
                  ),
                );
                if (scanned != null) codeCtrl.text = scanned;
              },
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Quét mã QR'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: codeCtrl,
              decoration: const InputDecoration(
                labelText: 'Hoặc nhập mã 8 ký tự (ABCD-2345)',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Hủy')),
          ElevatedButton(
            onPressed: () async {
              try {
                await widget.api.redeemPairingAsCaregiver(codeCtrl.text.trim());
                if (ctx.mounted) Navigator.pop(ctx);
                await _loadPatientsAndData();
              } catch (e) {
                if (ctx.mounted) {
                  ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(e.toString())));
                }
              }
            },
            child: const Text('Tham gia'),
          ),
        ],
      ),
    );
  }

  Future<void> _showGeneratePairingQr(String targetType, String title) async {
    final pid = _selectedPatientId;
    if (pid == null) return;
    try {
      final res = await widget.api.createPairingToken(pid, targetType);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 220,
                height: 220,
                child: QrImageView(data: res['qrPayload'] as String, version: QrVersions.auto),
              ),
              const SizedBox(height: 12),
              const Text('Hoặc nhập mã 8 ký tự (hiệu lực 10 phút, dùng 1 lần):'),
              const SizedBox(height: 6),
              SelectableText(
                res['humanCode'] as String,
                style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w900, letterSpacing: 2),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Đóng')),
          ],
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  /// Scenario 2: Primary Caregiver accidental tap override modal with MANDATORY reason + immutable Audit Log
  Future<void> _showOverrideModal(String doseInstanceId, Map<String, dynamic> item) async {
    String newStatus = 'PENDING';
    String reasonCode = 'PATIENT_ACCIDENTAL_TAP';
    final noteCtrl = TextEditingController(text: 'Bệnh nhân bấm nhầm lúc tay run');

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text('Sửa trạng thái (Audit Log): ${item['medicationName']}'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  initialValue: newStatus,
                  decoration: const InputDecoration(labelText: 'Trạng thái mới', border: OutlineInputBorder()),
                  items: const [
                    DropdownMenuItem(value: 'PENDING', child: Text('Mở khóa lại (Chờ uống)')),
                    DropdownMenuItem(value: 'CONFIRMED_BY_CAREGIVER', child: Text('Người chăm sóc đã cho uống')),
                    DropdownMenuItem(value: 'MISSED', child: Text('Đánh dấu chưa uống / bỏ qua')),
                    DropdownMenuItem(value: 'SKIPPED_PER_DOCTOR', child: Text('Ngưng theo chỉ định bác sĩ')),
                  ],
                  onChanged: (v) => setDlg(() => newStatus = v ?? 'PENDING'),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: reasonCode,
                  decoration: const InputDecoration(labelText: 'Lý do bắt buộc', border: OutlineInputBorder()),
                  items: const [
                    DropdownMenuItem(value: 'PATIENT_ACCIDENTAL_TAP', child: Text('Bệnh nhân bấm nhầm')),
                    DropdownMenuItem(value: 'PILLBOX_STILL_FULL', child: Text('Kiểm tra hộp thuốc còn nguyên viên')),
                    DropdownMenuItem(value: 'CAREGIVER_ASSISTED', child: Text('Người chăm sóc trực tiếp đưa thuốc')),
                    DropdownMenuItem(value: 'DOCTOR_INSTRUCTED_SKIP', child: Text('Bác sĩ chỉ định bỏ liều')),
                    DropdownMenuItem(value: 'OTHER', child: Text('Lý do khác')),
                  ],
                  onChanged: (v) => setDlg(() => reasonCode = v ?? 'PATIENT_ACCIDENTAL_TAP'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: noteCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Chi tiết ghi vào Lịch sử kiểm toán (bắt buộc)',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
            ElevatedButton(
              onPressed: () async {
                if (noteCtrl.text.trim().length < 2) return;
                await widget.api.overrideDoseItem(
                  patientId: _selectedPatientId!,
                  doseInstanceId: doseInstanceId,
                  itemId: item['id'] as String,
                  newStatus: newStatus,
                  reasonCode: reasonCode,
                  reasonNote: noteCtrl.text.trim(),
                );
                if (ctx.mounted) Navigator.pop(ctx, true);
              },
              child: const Text('Lưu & Ghi Audit Log'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) await _loadPatientsAndData();
  }

  Future<void> _showAccessibilityDialog() async {
    final pat = _activePatient;
    if (pat == null) return;
    final acc = AccessibilityConfig.fromJson(pat['accessibility_config_json'] as Map<String, dynamic>?);
    String gesture = acc.gestureType;
    double holdMs = acc.holdDurationMs.toDouble();
    String fontScale = acc.fontScaleLevel;
    bool sundowning = acc.sundowningEnabled;
    bool stepByStep = acc.stepByStepMultiPill;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Tùy chỉnh Tiếp cận WCAG 2.2 AAA cho máy Bệnh nhân'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  initialValue: gesture,
                  decoration: const InputDecoration(labelText: 'Kiểu xác nhận thao tác', border: OutlineInputBorder()),
                  items: const [
                    DropdownMenuItem(value: 'SINGLE_TAP', child: Text('Chạm đơn lớn (Alzheimer)')),
                    DropdownMenuItem(value: 'HOLD', child: Text('Chạm giữ vòng tròn tiến độ (Lọc rung tay PD)')),
                    DropdownMenuItem(value: 'SWIPE', child: Text('Vuốt ngang 80%')),
                  ],
                  onChanged: (v) => setDlg(() => gesture = v ?? 'HOLD'),
                ),
                if (gesture == 'HOLD') ...[
                  const SizedBox(height: 10),
                  Text('Thời gian nhấn giữ lọc rung tay: ${(holdMs / 1000).toStringAsFixed(1)} giây'),
                  Slider(
                    min: 300,
                    max: 1500,
                    divisions: 12,
                    value: holdMs,
                    onChanged: (v) => setDlg(() => holdMs = v),
                  ),
                ],
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: fontScale,
                  decoration: const InputDecoration(labelText: 'Mức cỡ chữ', border: OutlineInputBorder()),
                  items: const [
                    DropdownMenuItem(value: 'LARGE', child: Text('Lớn mặc định (20–24sp)')),
                    DropdownMenuItem(value: 'EXTRA_LARGE', child: Text('Rất lớn (+15%)')),
                    DropdownMenuItem(value: 'MAX', child: Text('Cực đại (+30%)')),
                  ],
                  onChanged: (v) => setDlg(() => fontScale = v ?? 'LARGE'),
                ),
                SwitchListTile(
                  value: sundowning,
                  onChanged: (v) => setDlg(() => sundowning = v),
                  title: const Text('Giao diện dịu mắt chiều tối (Sundowning 16:30–06:00)'),
                ),
                SwitchListTile(
                  value: stepByStep,
                  onChanged: (v) => setDlg(() => stepByStep = v),
                  title: const Text('Hiện từng thuốc một bước khi nhiều thuốc cùng giờ'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
            ElevatedButton(
              onPressed: () async {
                await widget.api.updatePatientSettings(_selectedPatientId!, {
                  'accessibilityConfig': {
                    'gestureType': gesture,
                    'holdDurationMs': holdMs.round(),
                    'fontScaleLevel': fontScale,
                    'sundowningEnabled': sundowning,
                    'sundowningStart': '16:30',
                    'sundowningEnd': '06:00',
                    'hapticEnabled': true,
                    'stepByStepMultiPill': stepByStep,
                  },
                });
                if (ctx.mounted) Navigator.pop(ctx, true);
              },
              child: const Text('Lưu cấu hình'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) await _loadPatientsAndData();
  }

  Widget _buildOutageBanner(NeuroPalette p) {
    final h = widget.api.healthNotifier;
    if (!h.serverOutageDetected) return const SizedBox.shrink();
    final since = h.outageStartedAt != null
        ? TimeOfDay.fromDateTime(h.outageStartedAt!).format(context)
        : '';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      color: p.softAlertBg,
      child: Text(
        '⚠️ Giám sát từ xa hiện đang gián đoạn do sự cố kết nối máy chủ${since.isNotEmpty ? ' (từ $since)' : ''}. Chuông nhắc cục bộ trên máy bệnh nhân vẫn hoạt động bình thường, nhưng bạn sẽ KHÔNG nhận được cảnh báo quên thuốc lúc này. Vui lòng chủ động gọi/kiểm tra trực tiếp.',
        style: TextStyle(color: p.softAlertFg, fontSize: 15, fontWeight: FontWeight.w800),
      ),
    );
  }

  Widget _buildScheduleSyncBanner(NeuroPalette p) {
    final sync = _scheduleData?['syncStatus'] as Map<String, dynamic>?;
    if (sync == null) return const SizedBox.shrink();
    final state = sync['syncBannerState'] as String? ?? 'NO_DEVICE_PAIRED';
    final sVer = sync['serverScheduleVersion'] ?? 1;
    final dVer = sync['deviceAppliedVersion'] ?? 0;

    Color bg = p.surface;
    Color fg = p.inkPrimary;
    String text;
    switch (state) {
      case 'APPLIED':
        bg = p.confirmedBg;
        fg = p.confirmedFg;
        text = '✓ Máy bệnh nhân đã áp dụng lịch mới nhất (v$dVer).';
        break;
      case 'PENDING_APPLY':
        bg = p.cautionBg;
        fg = p.cautionFg;
        text = '⏳ CHƯA ÁP DỤNG lên máy bệnh nhân (máy chủ v$sVer — máy bệnh nhân đang chạy lịch cũ v$dVer).';
        break;
      case 'APPLY_OVERDUE':
        bg = p.softAlertBg;
        fg = p.softAlertFg;
        text = '⚠️ QUÁ HẠN ĐỒNG BỘ: Máy bệnh nhân VẪN ĐANG CHẠY LỊCH CŨ (v$dVer thay vì v$sVer). Vui lòng kiểm tra mạng hoặc mở app trên máy bệnh nhân!';
        break;
      default:
        bg = p.cautionBg;
        fg = p.cautionFg;
        text = 'Chưa ghép đôi máy Bệnh nhân nào. Sang tab "Nhóm & Cài đặt" để tạo mã QR ghép đôi.';
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: fg.withValues(alpha: 0.4), width: 2),
      ),
      child: Text(text, style: TextStyle(color: fg, fontSize: 16, fontWeight: FontWeight.w800)),
    );
  }

  @override
  Widget build(BuildContext context) {
    const p = NeuroPalette.daylight;
    final pat = _activePatient;
    final pendingAnomalies = _clockAnomalies
        .where((a) => a['status'] == 'PENDING_CAREGIVER_DECISION')
        .toList();

    return Scaffold(
      backgroundColor: p.canvas,
      appBar: AppBar(
        backgroundColor: p.surface,
        title: Text(pat != null ? 'Giám sát: ${pat['display_name']}' : 'Người chăm sóc'),
        actions: [
          if (pat != null)
            IconButton(
              tooltip: 'Trung tâm thông báo',
              onPressed: _openNotificationCenter,
              icon: Badge(
                isLabelVisible: _unreadNotifications > 0,
                label: Text('$_unreadNotifications'),
                child: const Icon(Icons.notifications_outlined),
              ),
            ),
          IconButton(
            tooltip: 'Kiểm tra cập nhật (GitHub)',
            icon: Badge(
              isLabelVisible: _availableRelease?.updateAvailable == true,
              child: const Icon(Icons.system_update_alt_rounded),
            ),
            onPressed: () => _checkForAppUpdate(silent: false),
          ),
          IconButton(
            tooltip: 'Làm mới',
            icon: const Icon(Icons.refresh),
            onPressed: _loadPatientsAndData,
          ),
          IconButton(
            tooltip: 'Đăng xuất',
            icon: const Icon(Icons.logout),
            onPressed: () async {
              await widget.api.logoutCaregiver();
              await widget.localDb.removeKv('device_role');
              widget.onLogout();
            },
          ),
        ],
      ),
      body: Column(
        children: [
          _buildOutageBanner(p),
          if (_availableRelease?.updateAvailable == true)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              color: p.halo,
              child: Row(
                children: [
                  Icon(Icons.new_releases_outlined, color: p.inkPrimary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Có bản cập nhật mới ${_availableRelease!.tagName} trên GitHub',
                      style: TextStyle(fontWeight: FontWeight.w800, color: p.inkPrimary),
                    ),
                  ),
                  TextButton(
                    onPressed: () => _checkForAppUpdate(silent: false),
                    child: const Text('Cập nhật'),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : pat == null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text(
                                'Bạn chưa theo dõi hồ sơ bệnh nhân nào.',
                                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 18),
                              ElevatedButton.icon(
                                onPressed: _showCreatePatientDialog,
                                icon: const Icon(Icons.person_add),
                                label: const Text('Tạo hồ sơ bệnh nhân mới'),
                              ),
                              const SizedBox(height: 12),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(minimumSize: const Size(72, 64)),
                                onPressed: _showJoinByCodeDialog,
                                icon: const Icon(Icons.qr_code_scanner),
                                label: const Text('Quét QR / Nhập mã tham gia nhóm'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : IndexedStack(
                        index: _tabIndex,
                        children: [
                          // TAB 0: WATCHDOG MONITORING, CLOCK ANOMALIES & DOSES
                          RefreshIndicator(
                            onRefresh: _loadPatientsAndData,
                            child: ListView(
                              padding: const EdgeInsets.all(16),
                              children: [
                                if (_errorBanner != null)
                                  Text(_errorBanner!, style: TextStyle(color: p.softAlertFg)),
                                _buildScheduleSyncBanner(p),

                                // SCENARIO 5: Clock / Timezone Anomaly Review Cards
                                ...pendingAnomalies.map((a) => Container(
                                      margin: const EdgeInsets.only(bottom: 14),
                                      padding: const EdgeInsets.all(16),
                                      decoration: BoxDecoration(
                                        color: p.softAlertBg,
                                        borderRadius: BorderRadius.circular(16),
                                        border: Border.all(color: p.softAlertBorder, width: 2),
                                      ),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '⏰ Cảnh báo đồng hồ / múi giờ máy bệnh nhân (${a['anomaly_type']})',
                                            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: p.softAlertFg),
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            'Múi giờ: ${a['previous_tz']} → ${a['detected_tz']} (lệch ${a['drift_seconds']} giây). Hệ thống CHƯA tự dời lịch thuốc.',
                                            style: TextStyle(fontSize: 16, color: p.softAlertFg),
                                          ),
                                          const SizedBox(height: 16),
                              OutlinedButton.icon(
                                onPressed: () => _checkForAppUpdate(silent: false),
                                icon: const Icon(Icons.system_update_rounded),
                                label: const Text(
                                  'Kiểm tra cập nhật ứng dụng (v${AppUpdateService.currentAppVersion} • GitHub)',
                                ),
                              ),

                              if (_isPrimaryCaregiver) ...[
                                            const SizedBox(height: 12),
                                            Wrap(
                                              spacing: 10,
                                              runSpacing: 8,
                                              children: [
                                                OutlinedButton(
                                                  onPressed: () async {
                                                    await widget.api.decideClockAnomaly(
                                                      _selectedPatientId!,
                                                      a['id'] as String,
                                                      'KEPT_OLD_TZ',
                                                    );
                                                    await _loadPatientsAndData();
                                                  },
                                                  child: Text('Giữ giờ cũ (${a['previous_tz']})'),
                                                ),
                                                ElevatedButton(
                                                  onPressed: () async {
                                                    await widget.api.decideClockAnomaly(
                                                      _selectedPatientId!,
                                                      a['id'] as String,
                                                      'APPLIED_NEW_TZ',
                                                    );
                                                    await _loadPatientsAndData();
                                                  },
                                                  child: Text('Áp dụng giờ mới (${a['detected_tz']})'),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ],
                                      ),
                                    )),

                                // SCENARIOS 1, 6, 8: Watchdog Escalation Incidents & Multi-Caregiver Claiming
                                const Text('Cảnh báo Giám sát (Watchdog)', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                                const SizedBox(height: 8),
                                if (_incidents.isEmpty)
                                  const Card(
                                    child: Padding(
                                      padding: EdgeInsets.all(16),
                                      child: Text('Chưa có cảnh báo quá hạn nào.', style: TextStyle(fontSize: 16)),
                                    ),
                                  )
                                else
                                  ..._incidents.map((inc) {
                                    final st = inc['status'] as String;
                                    return Card(
                                      margin: const EdgeInsets.only(bottom: 12),
                                      color: st == 'RESOLVED' ? p.confirmedBg : p.cautionBg,
                                      child: Padding(
                                        padding: const EdgeInsets.all(14),
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              '[$st] ${inc['slot_label']}',
                                              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
                                            ),
                                            const SizedBox(height: 6),
                                            Text(inc['alert_message'] as String, style: const TextStyle(fontSize: 16)),
                                            if (st == 'CLAIMED') ...[
                                              const SizedBox(height: 8),
                                              Text(
                                                '📞 ${inc['claimed_by_name']} đang gọi kiểm tra — vui lòng chờ để tránh gọi dồn dập.',
                                                style: TextStyle(fontWeight: FontWeight.w800, color: p.ctaPrimaryBg),
                                              ),
                                            ],
                                            if (st != 'RESOLVED') ...[
                                              const SizedBox(height: 10),
                                              Wrap(
                                                spacing: 10,
                                                runSpacing: 8,
                                                children: [
                                                  ElevatedButton(
                                                    style: ElevatedButton.styleFrom(minimumSize: const Size(72, 48)),
                                                    onPressed: () async {
                                                      try {
                                                        await widget.api.claimIncident(_selectedPatientId!, inc['id'] as String);
                                                        await _loadPatientsAndData();
                                                      } catch (e) {
                                                        if (context.mounted) {
                                                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
                                                        }
                                                      }
                                                    },
                                                    child: const Text('Tôi đang gọi kiểm tra', style: TextStyle(fontSize: 16)),
                                                  ),
                                                  OutlinedButton(
                                                    onPressed: () async {
                                                      await widget.api.resolveIncident(_selectedPatientId!, inc['id'] as String);
                                                      await _loadPatientsAndData();
                                                    },
                                                    child: const Text('Đã hỗ trợ uống'),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    );
                                  }),

                                const SizedBox(height: 14),
                                const Text('Các cữ thuốc gần đây (24h)', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                                const SizedBox(height: 8),
                                ..._doses.map((d) {
                                  final items = (d['items'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>();
                                  final hasConflict = d['needs_conflict_review'] == true;
                                  return Card(
                                    margin: const EdgeInsets.only(bottom: 12),
                                    child: Padding(
                                      padding: const EdgeInsets.all(14),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '${d['slot_label']} — ${d['aggregate_status']}',
                                            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                                          ),
                                          if (hasConflict)
                                            Padding(
                                              padding: const EdgeInsets.only(top: 6),
                                              child: Text(
                                                '⚠️ Phát hiện chênh lệch đồng bộ offline! Vui lòng kiểm tra hộp thuốc và xác nhận lại trạng thái.',
                                                style: TextStyle(color: p.softAlertFg, fontWeight: FontWeight.w800),
                                              ),
                                            ),
                                          const Divider(),
                                          ...items.map((it) => ListTile(
                                                contentPadding: EdgeInsets.zero,
                                                title: Text(
                                                  '${it['medicationName']} ${it['dosageStrength']} (${it['expectedQty']} viên)',
                                                  style: const TextStyle(fontWeight: FontWeight.w700),
                                                ),
                                                subtitle: Text(
                                                  'Trạng thái: ${it['status']}${it['syncedLate'] == true ? ' (Đồng bộ muộn sau offline)' : ''}',
                                                ),
                                                trailing: _isPrimaryCaregiver
                                                    ? TextButton(
                                                        onPressed: () => _showOverrideModal(d['id'] as String, it),
                                                        child: const Text('Sửa / Audit'),
                                                      )
                                                    : null,
                                              )),
                                        ],
                                      ),
                                    ),
                                  );
                                }),

                                const SizedBox(height: 14),
                                const Text('Hộp thư Push / SMS Stub', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                                const SizedBox(height: 8),
                                ..._notifications.take(10).map((n) => Card(
                                      margin: const EdgeInsets.only(bottom: 8),
                                      child: ListTile(
                                        title: Text('${n['title']} [${n['channel']}]', style: const TextStyle(fontWeight: FontWeight.w700)),
                                        subtitle: Text('${n['body']}\nTrạng thái gửi: ${n['delivery_status']}'),
                                      ),
                                    )),
                              ],
                            ),
                          ),

                          // TAB 1: MEDICATIONS & GROUPED SCHEDULES (Online-Only)
                          ListView(
                            padding: const EdgeInsets.all(16),
                            children: [
                              _buildScheduleSyncBanner(p),
                              if (_isPrimaryCaregiver)
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 10,
                                  children: [
                                    ElevatedButton.icon(
                                      style: ElevatedButton.styleFrom(minimumSize: const Size(72, 56)),
                                      onPressed: () async {
                                        final ver = (_scheduleData?['patient']?['schedule_version'] as num?)?.toInt() ?? 1;
                                        final added = await CaregiverEditors.showAddMedicationDialog(
                                          context: context,
                                          api: widget.api,
                                          patientId: _selectedPatientId!,
                                          expectedScheduleVersion: ver,
                                        );
                                        if (added) await _loadPatientsAndData();
                                      },
                                      icon: const Icon(Icons.add_a_photo),
                                      label: const Text('Thêm thuốc + Ảnh thật', style: TextStyle(fontSize: 17)),
                                    ),
                                    ElevatedButton.icon(
                                      style: ElevatedButton.styleFrom(minimumSize: const Size(72, 56)),
                                      onPressed: _medications.isEmpty
                                          ? null
                                          : () async {
                                              final ver = (_scheduleData?['patient']?['schedule_version'] as num?)?.toInt() ?? 1;
                                              final groups = (_scheduleData?['groups'] as List<dynamic>? ?? [])
                                                  .cast<Map<String, dynamic>>();
                                              final added = await CaregiverEditors.showAddScheduleGroupDialog(
                                                context: context,
                                                api: widget.api,
                                                localDb: widget.localDb,
                                                patientId: _selectedPatientId!,
                                                expectedScheduleVersion: ver,
                                                medications: _medications,
                                                existingGroups: groups,
                                              );
                                              if (added) await _loadPatientsAndData();
                                            },
                                      icon: const Icon(Icons.alarm_add),
                                      label: const Text('Thêm khung giờ + Giọng nói', style: TextStyle(fontSize: 17)),
                                    ),
                                  ],
                                ),
                              const SizedBox(height: 16),
                              const Text('Danh sách thuốc đang dùng', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                              const SizedBox(height: 8),
                              ..._medications.map((m) => Card(
                                    margin: const EdgeInsets.only(bottom: 10),
                                    child: ListTile(
                                      title: Text('${m['name']} ${m['dosage_strength']}', style: const TextStyle(fontWeight: FontWeight.w800)),
                                      subtitle: Text(
                                        'Phiên bản hình dạng: v${m['active_appearance_version']} • Bữa ăn: ${m['meal_rule_type']}\n'
                                        '${m['missed_dose_doctor_instruction'] != null ? 'Chỉ dẫn quên liều BS: ${m['missed_dose_doctor_instruction']}' : 'Quên liều: Dùng thông điệp an toàn mặc định'}',
                                      ),
                                      trailing: _isPrimaryCaregiver
                                          ? TextButton(
                                              onPressed: () async {
                                                final ver = (_scheduleData?['patient']?['schedule_version'] as num?)?.toInt() ?? 1;
                                                final changed = await CaregiverEditors.showAppearanceChangeDialog(
                                                  context: context,
                                                  api: widget.api,
                                                  patientId: _selectedPatientId!,
                                                  medicationId: m['id'] as String,
                                                  medicationName: m['name'] as String,
                                                  expectedScheduleVersion: ver,
                                                );
                                                if (changed) await _loadPatientsAndData();
                                              },
                                              child: const Text('Đổi hãng/ảnh'),
                                            )
                                          : null,
                                    ),
                                  )),
                              const SizedBox(height: 14),
                              const Text('Khung giờ uống thuốc (Gộp nhiều thuốc)', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                              const SizedBox(height: 8),
                              ...((_scheduleData?['groups'] as List<dynamic>? ?? [])
                                  .cast<Map<String, dynamic>>()
                                  .map((g) {
                                final items = (g['items'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>();
                                return Card(
                                  margin: const EdgeInsets.only(bottom: 10),
                                  child: ListTile(
                                    leading: CircleAvatar(child: Text(g['local_time_hhmm'] as String)),
                                    title: Text('${g['label']} (${items.length} loại thuốc)', style: const TextStyle(fontWeight: FontWeight.w800)),
                                    subtitle: Text(
                                      items.map((it) => '• ${it['medication_name']} (${it['pill_quantity_decimal']} viên)').join('\n'),
                                    ),
                                    trailing: g['voice_recording_key'] != null ? const Icon(Icons.record_voice_over) : null,
                                  ),
                                );
                              })),
                            ],
                          ),

                          // TAB 2: PAIRING QR, RBAC, ACCESSIBILITY, AUDIT LOG & PDPL RIGHTS
                          ListView(
                            padding: const EdgeInsets.all(16),
                            children: [
                              const SizedBox(height: 16),
                              OutlinedButton.icon(
                                onPressed: () => _checkForAppUpdate(silent: false),
                                icon: const Icon(Icons.system_update_rounded),
                                label: const Text(
                                  'Kiểm tra cập nhật ứng dụng (v${AppUpdateService.currentAppVersion} • GitHub)',
                                ),
                              ),

                              if (_isPrimaryCaregiver) ...[
                                const Text('Ghép đôi thiết bị & Mời người thân', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 10,
                                  children: [
                                    ElevatedButton.icon(
                                      style: ElevatedButton.styleFrom(minimumSize: const Size(72, 52)),
                                      onPressed: () => _showGeneratePairingQr('PATIENT_DEVICE', 'QR ghép đôi Máy Bệnh nhân'),
                                      icon: const Icon(Icons.qr_code),
                                      label: const Text('Tạo QR Máy Bệnh nhân', style: TextStyle(fontSize: 16)),
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: () => _showGeneratePairingQr('FOLLOWER', 'QR mời Người theo dõi'),
                                      icon: const Icon(Icons.group_add),
                                      label: const Text('Mời Người theo dõi'),
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: () => _showGeneratePairingQr('PRIMARY_CAREGIVER', 'QR mời Người chăm sóc chính'),
                                      icon: const Icon(Icons.admin_panel_settings),
                                      label: const Text('Mời Người chăm sóc chính'),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 16),
                                ElevatedButton.icon(
                                  style: ElevatedButton.styleFrom(minimumSize: const Size(72, 56)),
                                  onPressed: _showAccessibilityDialog,
                                  icon: const Icon(Icons.accessibility_new),
                                  label: const Text('Tùy chỉnh lọc rung tay / Cỡ chữ / Sundowning', style: TextStyle(fontSize: 17)),
                                ),
                              ],

                              const SizedBox(height: 18),
                              const Text('Thành viên nhóm chăm sóc (Phân quyền & Thu hồi)', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                              const SizedBox(height: 8),
                              ..._caregivers.map((cg) => Card(
                                    child: ListTile(
                                      title: Text('${cg['full_name']} (${cg['role']})', style: const TextStyle(fontWeight: FontWeight.w700)),
                                      subtitle: Text('Trạng thái: ${cg['status']}'),
                                      trailing: (_isPrimaryCaregiver && cg['status'] == 'ACTIVE')
                                          ? TextButton(
                                              onPressed: () async {
                                                try {
                                                  await widget.api.revokeCaregiver(_selectedPatientId!, cg['id'] as String);
                                                  await _loadPatientsAndData();
                                                } catch (e) {
                                                  if (context.mounted) {
                                                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
                                                  }
                                                }
                                              },
                                              child: const Text('Thu hồi', style: TextStyle(color: Colors.red)),
                                            )
                                          : null,
                                    ),
                                  )),

                              const SizedBox(height: 18),
                              const Text('Lịch sử Kiểm toán bất biến (Audit Log)', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                              const SizedBox(height: 8),
                              ..._auditLogs.take(15).map((al) => Card(
                                    margin: const EdgeInsets.only(bottom: 6),
                                    child: ListTile(
                                      dense: true,
                                      title: Text('${al['action']} (${al['actor_role']})', style: const TextStyle(fontWeight: FontWeight.w700)),
                                      subtitle: Text(
                                        '${al['actor_name'] ?? al['actor_role']} • ${al['created_at_utc']}\n'
                                        '${al['reason_note'] ?? ''}',
                                      ),
                                    ),
                                  )),

                              const SizedBox(height: 16),
                              OutlinedButton.icon(
                                onPressed: () => _checkForAppUpdate(silent: false),
                                icon: const Icon(Icons.system_update_rounded),
                                label: const Text(
                                  'Kiểm tra cập nhật ứng dụng (v${AppUpdateService.currentAppVersion} • GitHub)',
                                ),
                              ),

                              if (_isPrimaryCaregiver) ...[
                                const Divider(height: 28),
                                const Text('Quyền dữ liệu cá nhân (Luật 91/2025/QH15)', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                                const SizedBox(height: 10),
                                OutlinedButton.icon(
                                  onPressed: () async {
                                    final jsonMap = await widget.api.exportPdplData(_selectedPatientId!);
                                    final pretty = const JsonEncoder.withIndent('  ').convert(jsonMap);
                                    await Clipboard.setData(ClipboardData(text: pretty));
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(content: Text('Đã xuất toàn bộ dữ liệu cá nhân JSON vào Clipboard.')),
                                      );
                                    }
                                  },
                                  icon: const Icon(Icons.download),
                                  label: const Text('Xuất toàn bộ dữ liệu bệnh nhân (JSON)'),
                                ),
                                const SizedBox(height: 10),
                                TextButton.icon(
                                  onPressed: () async {
                                    final confirm = await showDialog<bool>(
                                      context: context,
                                      builder: (ctx) => AlertDialog(
                                        title: const Text('Xóa vĩnh viễn hồ sơ bệnh nhân?'),
                                        content: const Text(
                                          'Toàn bộ lịch thuốc, ảnh thuốc thật, giọng nói và liên kết thiết bị sẽ bị xóa vĩnh viễn không thể khôi phục.',
                                        ),
                                        actions: [
                                          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
                                          ElevatedButton(
                                            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                                            onPressed: () => Navigator.pop(ctx, true),
                                            child: const Text('Xóa vĩnh viễn'),
                                          ),
                                        ],
                                      ),
                                    );
                                    if (confirm == true) {
                                      await widget.api.deletePatientPermanent(_selectedPatientId!);
                                      _selectedPatientId = null;
                                      await _loadPatientsAndData();
                                    }
                                  },
                                  icon: const Icon(Icons.delete_forever, color: Colors.red),
                                  label: const Text('Xóa vĩnh viễn hồ sơ & dữ liệu', style: TextStyle(color: Colors.red)),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
          ),
        ],
      ),
      bottomNavigationBar: pat == null
          ? null
          : NavigationBar(
              selectedIndex: _tabIndex,
              onDestinationSelected: (i) => setState(() => _tabIndex = i),
              destinations: const [
                NavigationDestination(icon: Icon(Icons.monitor_heart), label: 'Giám sát'),
                NavigationDestination(icon: Icon(Icons.medication), label: 'Thuốc & Lịch'),
                NavigationDestination(icon: Icon(Icons.people_alt), label: 'Nhóm & Cài đặt'),
              ],
            ),
    );
  }
}
