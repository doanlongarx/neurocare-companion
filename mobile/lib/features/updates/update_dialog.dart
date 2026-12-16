import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../core/theme/neuro_theme.dart';
import '../../data/remote/app_update_service.dart';
import '../../native_bridge/alarm_engine_bridge.dart';

/// Calm Ceramic-Porcelain In-App Update Dialog (GitHub Releases).
/// Shown ONLY in Caregiver Mode & PIN-protected Local Caregiver Panel — NEVER in Patient Mode.
class InAppUpdateDialog extends StatefulWidget {
  final AppReleaseInfo release;
  final AppUpdateService updateService;
  final AlarmEngineBridge alarmBridge;

  const InAppUpdateDialog({
    super.key,
    required this.release,
    required this.updateService,
    required this.alarmBridge,
  });

  static Future<void> show({
    required BuildContext context,
    required AppReleaseInfo release,
    required AppUpdateService updateService,
    required AlarmEngineBridge alarmBridge,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => InAppUpdateDialog(
        release: release,
        updateService: updateService,
        alarmBridge: alarmBridge,
      ),
    );
  }

  @override
  State<InAppUpdateDialog> createState() => _InAppUpdateDialogState();
}

class _InAppUpdateDialogState extends State<InAppUpdateDialog> {
  bool _downloading = false;
  double _progress = 0.0;
  String? _statusText;
  String? _error;

  Future<void> _startUpdate() async {
    setState(() {
      _downloading = true;
      _progress = 0.0;
      _error = null;
      _statusText = 'Đang tải gói cài đặt APK từ GitHub Releases...';
    });

    try {
      final canInstall = await widget.alarmBridge.canRequestPackageInstalls();
      if (!canInstall) {
        setState(() {
          _downloading = false;
          _statusText =
              'Cần bật quyền "Cài đặt ứng dụng không xác định" cho NeuroCare Companion để cập nhật trực tiếp.';
        });
        await widget.alarmBridge.openInstallUnknownAppsSettings();
        return;
      }

      final file = await widget.updateService.downloadAndVerifyApk(
        widget.release,
        onProgress: (p) {
          if (mounted) {
            setState(() {
              _progress = p;
              _statusText = p >= 1.0
                  ? 'Đang kiểm tra toàn vẹn SHA-256 & mở trình cài đặt...'
                  : 'Đang tải bản cập nhật (${(p * 100).round()}%)...';
            });
          }
        },
      );

      await widget.alarmBridge.installDownloadedApk(file.path);
      if (mounted) {
        setState(() {
          _downloading = false;
          _statusText = 'Đã mở trình cài đặt Android. Xác nhận "Cập nhật" để hoàn tất.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _downloading = false;
          _error = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    const p = NeuroPalette.daylight;
    final rel = widget.release;

    return AlertDialog(
      backgroundColor: p.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(26),
        side: BorderSide(color: p.border),
      ),
      title: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(color: p.halo, shape: BoxShape.circle),
            child: Icon(Icons.system_update_rounded, color: p.inkPrimary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              rel.updateAvailable
                  ? 'Có bản cập nhật mới (${rel.tagName})'
                  : 'Kiểm tra cập nhật ứng dụng',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: p.inkPrimary),
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Phiên bản hiện tại: v${rel.currentVersion}  •  Mới nhất trên GitHub: v${rel.latestVersion}',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: p.inkSecondary),
            ),
            const SizedBox(height: 12),
            if (rel.updateAvailable && rel.releaseNotes.isNotEmpty) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: p.canvas,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: p.border),
                ),
                child: Text(
                  rel.releaseNotes,
                  style: TextStyle(fontSize: 15, color: p.inkPrimary, height: 1.45),
                ),
              ),
              const SizedBox(height: 12),
            ] else if (rel.statusMessage != null) ...[
              Text(rel.statusMessage!, style: TextStyle(fontSize: 16, color: p.inkPrimary)),
              const SizedBox(height: 12),
            ],
            if (_downloading) ...[
              LinearProgressIndicator(value: _progress > 0 ? _progress : null),
              const SizedBox(height: 8),
            ],
            if (_statusText != null)
              Text(_statusText!, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: p.accentSage)),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: p.softAlertFg)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _downloading ? null : () => Navigator.pop(context),
          child: const Text('Đóng'),
        ),
        if (rel.htmlUrl.isNotEmpty)
          OutlinedButton(
            onPressed: _downloading
                ? null
                : () async {
                    final uri = Uri.tryParse(rel.htmlUrl);
                    if (uri != null) await launchUrl(uri, mode: LaunchMode.externalApplication);
                  },
            child: const Text('Xem trên GitHub'),
          ),
        if (rel.updateAvailable && rel.apkDownloadUrl != null)
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(minimumSize: const Size(72, 48)),
            onPressed: _downloading ? null : _startUpdate,
            icon: const Icon(Icons.download_rounded),
            label: const Text('Tải & Cài đặt ngay', style: TextStyle(fontSize: 16)),
          ),
      ],
    );
  }
}
