import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';
import '../../core/i18n/app_strings.dart';
import '../../core/models/models.dart';
import '../../core/theme/neuro_theme.dart';
import '../../core/widgets/adaptive_confirm_button.dart';
import '../../data/local/encrypted_local_db.dart';
import '../../data/sync/patient_sync_coordinator.dart';
import '../../native_bridge/alarm_engine_bridge.dart';

/// Full-Screen Medication Reminder & Late Dose Screen (Scenarios 2, 3, 4):
/// - Real high-res pill photo + zoom + blister/bottle photo toggle + appearance-change notice
/// - Grouped slot with INDEPENDENT confirmation per pill (vertical OR step-by-step for AD)
/// - Caregiver voice replay button
/// - Locked immediately after confirmation (NO patient Undo button!)
/// - Overdue/Late view: verbatim doctor instruction OR single hard-coded safe default + actual time logger
class MedicationAlertScreen extends StatefulWidget {
  final LocalDoseInstance dose;
  final AccessibilityConfig accessibility;
  final String confirmationPolicy; // PATIENT_SELF | CAREGIVER_ONLY | PHOTO_ASSISTED
  final List<Map<String, dynamic>> emergencyContacts;
  final NeuroPalette palette;
  final EncryptedLocalDb localDb;
  final PatientSyncCoordinator syncCoordinator;
  final AlarmEngineBridge alarmBridge;
  final VoidCallback onUpdated;

  const MedicationAlertScreen({
    super.key,
    required this.dose,
    required this.accessibility,
    required this.confirmationPolicy,
    required this.emergencyContacts,
    required this.palette,
    required this.localDb,
    required this.syncCoordinator,
    required this.alarmBridge,
    required this.onUpdated,
  });

  @override
  State<MedicationAlertScreen> createState() => _MedicationAlertScreenState();
}

class _MedicationAlertScreenState extends State<MedicationAlertScreen> {
  final _audioPlayer = AudioPlayer();
  final _uuid = const Uuid();
  late List<LocalDoseItem> _items;
  final Map<String, bool> _showPackPhoto = {};
  int _stepIndex = 0;

  @override
  void initState() {
    super.initState();
    _items = List.of(widget.dose.items);
    widget.alarmBridge.stopRingingAudio();
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    super.dispose();
  }

  Future<void> _replayCaregiverVoice() async {
    final path = widget.dose.localVoicePath;
    if (path != null && File(path).existsSync()) {
      await _audioPlayer.stop();
      await _audioPlayer.play(DeviceFileSource(path));
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Chưa có bản thu âm giọng người thân cho khung giờ này.')),
      );
    }
  }

  Future<void> _callContact(String? phone) async {
    if (phone == null || phone.trim().isEmpty) return;
    final uri = Uri(scheme: 'tel', path: phone.trim());
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    }
  }

  String? _findPhoneByTypes(List<String> types) {
    for (final t in types) {
      for (final c in widget.emergencyContacts) {
        if (c['type'] == t && (c['phone'] as String?)?.isNotEmpty == true) {
          return c['phone'] as String;
        }
      }
    }
    return null;
  }

  Future<void> _confirmSinglePill(LocalDoseItem item, {DateTime? lateActualTime}) async {
    final isLate = lateActualTime != null;
    final takenUtc = (lateActualTime ?? DateTime.now()).toUtc();
    final eventId = _uuid.v4();

    await widget.localDb.confirmDoseItemLocally(
      clientEventId: eventId,
      doseInstanceId: widget.dose.id,
      medicationId: item.medicationId,
      takenAtUtc: takenUtc,
      isLateRecord: isLate,
    );

    setState(() {
      _items = _items.map((it) {
        if (it.id != item.id) return it;
        return it.copyWith(
          status: isLate ? 'TAKEN_LATE' : 'CONFIRMED_BY_PATIENT',
          actualTakenAtUtc: takenUtc,
          isLockedForPatient: true,
        );
      }).toList();
      if (_stepIndex < _items.length - 1) {
        _stepIndex++;
      }
    });

    if (_items.every((it) => it.isConfirmed)) {
      await widget.alarmBridge.cancelDoseGroupAlarm(widget.dose.id);
    }

    widget.onUpdated();
    // Flush outbox asynchronously (still works 100% offline if no network)
    widget.syncCoordinator.syncNow(reason: 'DOSE_CONFIRMED');
  }

  Future<void> _recordLateTimeFlow(LocalDoseItem item) async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.now(),
      helpText: 'Chọn giờ đã uống thực tế (không kèm khuyến cáo y khoa)',
    );
    if (picked == null || !mounted) return;
    final now = DateTime.now();
    final actualLocal = DateTime(now.year, now.month, now.day, picked.hour, picked.minute);
    await _confirmSinglePill(item, lateActualTime: actualLocal);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Đã ghi nhận giờ uống thực tế phục vụ theo dõi điều trị. Các liều tiếp theo giữ nguyên theo lịch gốc.',
          ),
        ),
      );
    }
  }

  void _openZoomedPhoto(String filePath, String title) {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: Stack(
          children: [
            Center(
              child: InteractiveViewer(
                minScale: 1.0,
                maxScale: 4.0,
                child: Image.file(File(filePath), fit: BoxFit.contain),
              ),
            ),
            Positioned(
              top: 40,
              left: 16,
              right: 16,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w800),
                    ),
                  ),
                  IconButton.filled(
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close, size: 32),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPillCountVisual(double qty, NeuroPalette p) {
    final fullCount = qty.floor().clamp(0, 6);
    final hasHalf = (qty - fullCount) >= 0.4;
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (var i = 0; i < fullCount; i++)
          Icon(Icons.circle, size: 22, color: p.ctaPrimaryBg),
        if (hasHalf)
          Icon(Icons.contrast, size: 22, color: p.ctaPrimaryBg),
        Text(
          AppCopy.formatPillQty(qty),
          style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900, color: p.ctaPrimaryBg),
        ),
      ],
    );
  }

  Widget _buildSingleMedicationCard(LocalDoseItem item, int index) {
    final p = widget.palette;
    final showPack = _showPackPhoto[item.id] ?? false;
    final photoPath = showPack ? item.localPackPhotoPath : item.localPillPhotoPath;
    final mealNote = AppCopy.mealRuleLabelVi(item.mealRuleType, item.mealOffsetMinutes);
    final isOverdue = widget.dose.isOverdueLate && !item.isConfirmed;
    final caregiverPhone = _findPhoneByTypes(['CAREGIVER']);
    final doctorPhone = _findPhoneByTypes(['DOCTOR', 'PHARMACIST']);

    return Container(
      margin: const EdgeInsets.only(bottom: 22),
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: item.isConfirmed ? p.confirmedBg : p.surface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(
          color: item.isConfirmed ? p.confirmedBorder : p.border,
          width: item.isConfirmed ? 2.5 : 1.25,
        ),
        boxShadow: p.softCardShadows,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 20,
                backgroundColor: p.ctaPrimaryBg,
                child: Text(
                  '${index + 1}',
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w900,
                    color: p.ctaPrimaryFg,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  '${item.medicationName} ${item.dosageStrength}',
                  style: TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w900,
                    color: p.inkPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _buildPillCountVisual(item.expectedQty, p),

          // Generic / batch appearance change safety notice (7-day window)
          if (item.isRecentlyChangedAppearance) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: p.cautionBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: p.cautionBorder, width: 2),
              ),
              child: Text(
                'Lưu ý đổi hãng/lô thuốc: Hình dạng hoặc màu sắc viên thuốc này vừa được người thân cập nhật ảnh mới${item.manufacturerBatchNote != null ? ' (${item.manufacturerBatchNote})' : ''}.',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: p.cautionFg),
              ),
            ),
          ],

          if (mealNote.isNotEmpty) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Icon(Icons.restaurant, size: 22, color: p.inkSecondary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    mealNote,
                    style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: p.inkSecondary),
                  ),
                ),
              ],
            ),
          ],

          const SizedBox(height: 16),

          // High-resolution real pill photo inside soft porcelain halo stage + toggle pack photo + tap to zoom
          GestureDetector(
            onTap: photoPath != null
                ? () => _openZoomedPhoto(photoPath, '${item.medicationName} (${showPack ? "Vỉ/Lọ thuốc" : "Viên thuốc"})')
                : null,
            child: Container(
              height: 240,
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: p.halo,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: p.border, width: 1.25),
              ),
              child: photoPath != null && File(photoPath).existsSync()
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.file(File(photoPath), fit: BoxFit.cover),
                          Positioned(
                            right: 10,
                            bottom: 10,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                              decoration: BoxDecoration(
                                color: p.ctaPrimaryBg.withValues(alpha: 0.88),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: const Row(
                                children: [
                                  Icon(Icons.zoom_in, color: Colors.white, size: 20),
                                  SizedBox(width: 6),
                                  Text('Chạm để phóng to', style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700)),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  : Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            width: 112,
                            height: 112,
                            decoration: BoxDecoration(
                              color: p.surface,
                              shape: BoxShape.circle,
                              boxShadow: p.softCardShadows,
                            ),
                            child: Icon(Icons.medication_outlined, size: 58, color: p.inkSecondary),
                          ),
                          const SizedBox(height: 14),
                          Text(
                            showPack
                                ? 'Chưa có ảnh vỉ / lọ thuốc'
                                : 'Chưa có ảnh viên thuốc thật',
                            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: p.inkSecondary),
                          ),
                        ],
                      ),
                    ),
            ),
          ),

          if (item.localPackPhotoPath != null) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              height: 58,
              child: OutlinedButton.icon(
                onPressed: () => setState(() => _showPackPhoto[item.id] = !showPack),
                icon: const Icon(Icons.photo_library_outlined),
                label: Text(
                  showPack ? 'Quay lại ảnh VIÊN THUỐC' : 'Xem ảnh VỈ / LỌ THUỐC',
                  style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],

          const SizedBox(height: 20),

          // LOCKED CONFIRMED STATE (Scenario 2: ZERO Undo button for Patient!)
          if (item.isConfirmed) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: p.confirmedBg,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: p.confirmedBorder, width: 2),
              ),
              child: Row(
                children: [
                  Icon(Icons.verified_rounded, size: 42, color: p.confirmedFg),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      item.actualTakenAtUtc != null
                          ? 'Đã xác nhận lúc ${TimeOfDay.fromDateTime(item.actualTakenAtUtc!.toLocal()).format(context)}. (Đã khóa chống uống trùng)'
                          : 'Đã xác nhận uống thuốc này. (Đã khóa chống uống trùng)',
                      style: TextStyle(
                        fontSize: 21,
                        fontWeight: FontWeight.w800,
                        color: p.confirmedFg,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (isOverdue) ...[
            // SCENARIO 3: MANDATORY SAFE MISSED/LATE DOSE VIEW — ZERO MEDICAL ADVICE!
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: p.cautionBg,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: p.cautionBorder, width: 3),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.missedDoseDoctorInstruction?.trim().isNotEmpty == true
                        ? 'Hướng dẫn đã lưu từ bác sĩ / dược sĩ cho thuốc này:'
                        : 'Cảnh báo an toàn quá giờ uống thuốc:',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: p.cautionFg),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    item.missedDoseDoctorInstruction?.trim().isNotEmpty == true
                        ? item.missedDoseDoctorInstruction!.trim()
                        : AppCopy.missedDoseSafeDefault,
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: p.cautionFg, height: 1.4),
                  ),
                  const SizedBox(height: 16),
                  if (caregiverPhone != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: SizedBox(
                        width: double.infinity,
                        height: 76,
                        child: ElevatedButton.icon(
                          onPressed: () => _callContact(caregiverPhone),
                          icon: const Icon(Icons.phone_in_talk, size: 32),
                          label: const Text('Gọi Người chăm sóc', style: TextStyle(fontSize: 24)),
                        ),
                      ),
                    ),
                  if (doctorPhone != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: SizedBox(
                        width: double.infinity,
                        height: 72,
                        child: OutlinedButton.icon(
                          onPressed: () => _callContact(doctorPhone),
                          icon: const Icon(Icons.local_hospital, size: 28),
                          label: const Text('Gọi Bác sĩ / Dược sĩ', style: TextStyle(fontSize: 22)),
                        ),
                      ),
                    ),
                  const SizedBox(height: 6),
                  SizedBox(
                    width: double.infinity,
                    height: 76,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        side: BorderSide(color: p.cautionBorder, width: 2.5),
                      ),
                      onPressed: () => _recordLateTimeFlow(item),
                      icon: Icon(Icons.access_time_filled, color: p.cautionFg, size: 28),
                      label: Text(
                        'Ghi nhận giờ đã uống thực tế',
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: p.cautionFg),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (widget.confirmationPolicy == 'CAREGIVER_ONLY') ...[
            // Moderate/severe AD safeguard: caregiver direct confirmation required
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: p.cautionBg,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: p.cautionBorder, width: 2),
              ),
              child: Text(
                'Chế độ Người chăm sóc trực tiếp xác nhận đang bật. Vui lòng nhờ người thân đưa thuốc và xác nhận trên máy Người chăm sóc.',
                style: TextStyle(fontSize: 21, fontWeight: FontWeight.w700, color: p.cautionFg),
              ),
            ),
          ] else ...[
            AdaptiveConfirmButton(
              label: 'ĐÃ UỐNG THUỐC NÀY',
              gestureType: widget.accessibility.gestureType,
              holdDurationMs: widget.accessibility.holdDurationMs,
              hapticEnabled: widget.accessibility.hapticEnabled,
              palette: p,
              onConfirmed: () => _confirmSinglePill(item),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final confirmedCount = _items.where((i) => i.isConfirmed).length;
    final scheduledLocal = widget.dose.scheduledAtUtc.toLocal();
    final hhmm =
        '${scheduledLocal.hour.toString().padLeft(2, '0')}:${scheduledLocal.minute.toString().padLeft(2, '0')}';

    return Scaffold(
      backgroundColor: p.canvas,
      appBar: AppBar(
        backgroundColor: p.surface,
        title: Text(
          '${widget.dose.slotLabel} ($hhmm) • $confirmedCount/${_items.length} thuốc',
          style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: p.inkPrimary),
        ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            // Replay caregiver voice prompt
            if (widget.dose.localVoicePath != null) ...[
              SizedBox(
                height: 76,
                child: ElevatedButton.icon(
                  onPressed: _replayCaregiverVoice,
                  icon: const Icon(Icons.volume_up_rounded, size: 34),
                  label: const Text(
                    'Nghe lại lời nhắc của người thân',
                    style: TextStyle(fontSize: 22),
                  ),
                ),
              ),
              const SizedBox(height: 20),
            ],

            if (widget.accessibility.stepByStepMultiPill && _items.length > 1) ...[
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Thuốc ${_stepIndex + 1} / ${_items.length}',
                    style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900, color: p.inkPrimary),
                  ),
                  Row(
                    children: [
                      OutlinedButton(
                        onPressed: _stepIndex > 0 ? () => setState(() => _stepIndex--) : null,
                        child: const Text('← Trước', style: TextStyle(fontSize: 18)),
                      ),
                      const SizedBox(width: 12),
                      OutlinedButton(
                        onPressed: _stepIndex < _items.length - 1
                            ? () => setState(() => _stepIndex++)
                            : null,
                        child: const Text('Tiếp →', style: TextStyle(fontSize: 18)),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 14),
              _buildSingleMedicationCard(_items[_stepIndex], _stepIndex),
            ] else ...[
              for (var i = 0; i < _items.length; i++)
                _buildSingleMedicationCard(_items[i], i),
            ],

            if (_items.every((it) => it.isConfirmed)) ...[
              const SizedBox(height: 8),
              SizedBox(
                height: 84,
                child: ElevatedButton.icon(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.home_rounded, size: 34),
                  label: const Text('Xong — Về màn hình chính', style: TextStyle(fontSize: 26)),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
