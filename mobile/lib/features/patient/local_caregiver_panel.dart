import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../core/i18n/app_strings.dart';
import '../../core/models/models.dart';
import '../../core/theme/neuro_theme.dart';
import '../../data/local/encrypted_local_db.dart';
import '../../data/remote/api_client.dart';
import '../../data/remote/app_update_service.dart';
import '../../data/sync/patient_sync_coordinator.dart';
import '../../native_bridge/alarm_engine_bridge.dart';
import '../updates/update_dialog.dart';

/// Unlocked via 3-second hold + Caregiver PIN / Biometric on the Patient Device.
/// Provides OS Permission Health Audit (Exact Alarm + Full-Screen Intent + Notifications + OEM Battery),
/// 5-second Native Alarm Real-Device Test, Server URL Config, and safe sync diagnostics.
class LocalCaregiverPanel extends StatefulWidget {
  final EncryptedLocalDb localDb;
  final NeuroCareApiClient api;
  final AlarmEngineBridge alarmBridge;
  final PatientSyncCoordinator syncCoordinator;
  final List<LocalDoseInstance> doses;
  final VoidCallback onResetRole;

  const LocalCaregiverPanel({
    super.key,
    required this.localDb,
    required this.api,
    required this.alarmBridge,
    required this.syncCoordinator,
    required this.doses,
    required this.onResetRole,
  });

  @override
  State<LocalCaregiverPanel> createState() => _LocalCaregiverPanelState();
}

class _LocalCaregiverPanelState extends State<LocalCaregiverPanel>
    with WidgetsBindingObserver {
  SystemHealthSnapshot? _health;
  String _serverUrl = '';
  int _outboxCount = 0;
  String? _statusMsg;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _load();
    }
  }

  Future<void> _load() async {
    final h = await widget.alarmBridge.checkSystemHealth();
    final url = await widget.api.getBaseUrl();
    final outbox = await widget.localDb.pendingOutboxCount();
    if (mounted) {
      setState(() {
        _health = h;
        _serverUrl = url;
        _outboxCount = outbox;
      });
    }
  }

  Future<void> _requestNotifRuntime() async {
    await Permission.notification.request();
    await _load();
  }

  Future<void> _trigger5SecTestAlarm() async {
    final targetId = widget.doses.isNotEmpty ? widget.doses.first.id : 'test_alarm_slot';
    final res = await widget.alarmBridge.triggerTestAlarmNow(
      doseGroupId: targetId,
      delaySeconds: 5,
    );
    if (mounted) {
      setState(() {
        _statusMsg =
            'Đã đặt chuông kiểm thử Native sau 5 giây (khóa màn hình ngay để test Full-Screen + USAGE_ALARM). Kết quả: $res';
      });
    }
  }

  Future<void> _editServerUrl() async {
    final ctrl = TextEditingController(text: _serverUrl);
    ConnectionTestResult? testRes;
    bool testing = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Đổi địa chỉ Backend cục bộ'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: ctrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'http://192.168.1.42:3000 hoặc http://127.0.0.1:3000',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: testing
                    ? null
                    : () async {
                        setDlg(() => testing = true);
                        await widget.api.setBaseUrl(ctrl.text);
                        final saved = await widget.api.getBaseUrl();
                        ctrl.text = saved;
                        final r = await widget.api.testServerConnection(saved);
                        setDlg(() {
                          testing = false;
                          testRes = r;
                        });
                      },
                icon: const Icon(Icons.network_check_rounded),
                label: Text(testing ? 'Đang kiểm tra...' : 'Kiểm tra kết nối'),
              ),
              if (testRes != null) ...[
                const SizedBox(height: 8),
                Text(
                  testRes!.summaryVi,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: testRes!.ok ? Colors.green.shade800 : Colors.red.shade800,
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Đóng')),
            ElevatedButton(
              onPressed: () async {
                await widget.api.setBaseUrl(ctrl.text);
                if (ctx.mounted) Navigator.pop(ctx);
                await _load();
              },
              child: const Text('Lưu'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const p = NeuroPalette.daylight;
    final h = _health;

    return Scaffold(
      backgroundColor: p.canvas,
      appBar: AppBar(
        title: const Text('Cài đặt Người chăm sóc cục bộ'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(18),
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: p.surface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: p.border, width: 2),
            ),
            child: const Text(
              'Lưu ý GĐ1: Để tránh xung đột lịch khi nhiều người cùng sửa, mọi thao tác thêm/sửa/xóa lịch thuốc yêu cầu có kết nối mạng và thực hiện trên máy Người chăm sóc (hoặc khi trực tuyến).',
              style: TextStyle(fontSize: 16, height: 1.4),
            ),
          ),
          const SizedBox(height: 16),

          if (h != null) ...[
            Text(
              '1. Kiểm tra Quyền Báo thức Hệ thống (${h.platform} ${h.osVersion} • API ${h.apiLevel})',
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 10),
            _permTile(
              title: 'Báo thức chính xác (SCHEDULE_EXACT_ALARM)',
              granted: h.exactAlarmGranted,
              onFix: () => widget.alarmBridge.requestPermission('exact_alarm'),
            ),
            _permTile(
              title: 'Hiển thị toàn màn hình (Full-Screen Intent)',
              granted: h.fullScreenIntentGranted,
              onFix: () => widget.alarmBridge.requestPermission('full_screen'),
            ),
            _permTile(
              title: 'Thông báo (POST_NOTIFICATIONS)',
              granted: h.notificationsGranted,
              onFix: _requestNotifRuntime,
            ),
            _permTile(
              title: 'Tắt tối ưu hóa pin (Battery Exemption)',
              granted: h.batteryOptimizationIgnored,
              onFix: () => widget.alarmBridge.requestPermission('battery_guide'),
            ),
            if (h.oemBatteryGuide.isNotEmpty)
              Container(
                margin: const EdgeInsets.only(top: 8),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: p.cautionBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: p.cautionBorder),
                ),
                child: Text(
                  'Hướng dẫn hãng ${h.manufacturer}: ${h.oemBatteryGuide}',
                  style: TextStyle(fontSize: 16, color: p.cautionFg, fontWeight: FontWeight.w600),
                ),
              ),
            if (h.clockReviewRequired)
              Container(
                margin: const EdgeInsets.only(top: 10),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: p.softAlertBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: p.softAlertBorder, width: 2),
                ),
                child: Text(
                  'Cảnh báo Kịch bản 5: Đồng hồ hoặc múi giờ máy đã thay đổi (hiện tại: ${h.currentTimezoneId}, Giờ tự động=${h.autoTimeEnabled ? "Bật" : "Tắt"}). Hệ thống đang bù độ lệch và chờ Người chăm sóc chính xác nhận giữ/đổi lịch.',
                  style: TextStyle(fontSize: 16, color: p.softAlertFg, fontWeight: FontWeight.w700),
                ),
              ),
          ],

          const SizedBox(height: 20),
          const Text(
            '2. Kiểm thử Báo thức Native & Đồng bộ',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 10),
          ElevatedButton.icon(
            onPressed: _trigger5SecTestAlarm,
            icon: const Icon(Icons.alarm_on_rounded),
            label: const Text('Đặt chuông test Native sau 5 giây'),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(72, 64)),
            onPressed: () async {
              await widget.syncCoordinator.syncNow(reason: 'MANUAL_LOCAL_PANEL');
              await _load();
              if (mounted) {
                setState(() => _statusMsg = 'Đã đồng bộ xong (hàng đợi offline còn $_outboxCount mục).');
              }
            },
            icon: const Icon(Icons.sync),
            label: Text('Đồng bộ ngay với Server (Outbox: $_outboxCount)'),
          ),
          const SizedBox(height: 12),
          ListTile(
            tileColor: p.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: p.border),
            ),
            title: const Text('Địa chỉ Backend cục bộ'),
            subtitle: Text(_serverUrl),
            trailing: const Icon(Icons.edit),
            onTap: _editServerUrl,
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(72, 60)),
            onPressed: () async {
              final svc = AppUpdateService();
              final info = await svc.checkLatestRelease(backendBaseUrl: _serverUrl);
              if (context.mounted) {
                await InAppUpdateDialog.show(
                  context: context,
                  release: info,
                  updateService: svc,
                  alarmBridge: widget.alarmBridge,
                );
              }
            },
            icon: const Icon(Icons.system_update_rounded),
            label: const Text('Kiểm tra & Cập nhật ứng dụng (GitHub Releases)'),
          ),
          if (_statusMsg != null) ...[
            const SizedBox(height: 12),
            Text(_statusMsg!, style: TextStyle(color: p.confirmedFg, fontSize: 16, fontWeight: FontWeight.w700)),
          ],

          const SizedBox(height: 24),
          const Text(AppCopy.honestAlarmDisclosure, style: TextStyle(fontSize: 15)),
          const SizedBox(height: 20),
          TextButton.icon(
            onPressed: () async {
              await widget.api.clearPatientDeviceCredentials();
              await widget.localDb.wipeAllLocalData();
              if (context.mounted) {
                Navigator.of(context).pop();
                widget.onResetRole();
              }
            },
            icon: const Icon(Icons.logout, color: Colors.red),
            label: const Text('Hủy ghép đôi & Quay lại Onboarding', style: TextStyle(color: Colors.red, fontSize: 17)),
          ),
        ],
      ),
    );
  }

  Widget _permTile({
    required String title,
    required bool granted,
    required VoidCallback onFix,
  }) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        leading: Icon(
          granted ? Icons.check_circle : Icons.warning_amber_rounded,
          color: granted ? Colors.green.shade700 : Colors.orange.shade800,
          size: 32,
        ),
        title: Text(title, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        subtitle: Text(granted ? 'Đã bật' : 'Chưa bật — chạm để mở cài đặt'),
        trailing: granted
            ? null
            : ElevatedButton(
                style: ElevatedButton.styleFrom(minimumSize: const Size(72, 44), padding: const EdgeInsets.symmetric(horizontal: 14)),
                onPressed: onFix,
                child: const Text('Bật', style: TextStyle(fontSize: 16)),
              ),
      ),
    );
  }
}
