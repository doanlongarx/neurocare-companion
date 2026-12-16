import 'dart:io';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';
import '../../data/local/encrypted_local_db.dart';
import '../../data/remote/api_client.dart';

/// Modal dialogs for Primary Caregiver online-only CRUD:
/// - Add Medication with Real Pill Photo + Pack Photo + Meal Rules + Verbatim Doctor Missed-Dose Rule
/// - Pill Appearance / Generic Batch Change (mandatory NEW real pill photo!)
/// - Grouped Schedule Slot Editor with Multiple Pills + Caregiver Voice Recorder (.m4a)
class CaregiverEditors {
  static Future<bool> showAddMedicationDialog({
    required BuildContext context,
    required NeuroCareApiClient api,
    required String patientId,
    required int expectedScheduleVersion,
  }) async {
    final nameCtrl = TextEditingController();
    final strengthCtrl = TextEditingController();
    final batchCtrl = TextEditingController();
    final doctorRuleCtrl = TextEditingController();
    String mealRule = 'NONE';
    int mealOffset = 30;
    File? pillPhoto;
    File? packPhoto;
    bool saving = false;
    String? error;
    final picker = ImagePicker();

    final created = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Thêm thuốc & Chụp ảnh thật'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(error!, style: const TextStyle(color: Colors.red, fontWeight: FontWeight.w700)),
                  ),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Tên thuốc (VD: Madopar)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: strengthCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Hàm lượng (VD: 200/50mg)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: mealRule,
                  decoration: const InputDecoration(
                    labelText: 'Quy tắc bữa ăn cá nhân hóa',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'NONE', child: Text('Không yêu cầu đặc biệt')),
                    DropdownMenuItem(value: 'BEFORE_MEAL', child: Text('Uống trước bữa ăn')),
                    DropdownMenuItem(value: 'AFTER_MEAL', child: Text('Uống sau bữa ăn')),
                    DropdownMenuItem(
                      value: 'AVOID_HIGH_PROTEIN_WINDOW',
                      child: Text('Cách bữa ăn giàu đạm (Levodopa)'),
                    ),
                  ],
                  onChanged: (v) => setDlg(() => mealRule = v ?? 'NONE'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: batchCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Hãng / Ghi chú hình dạng (VD: Viên tròn màu hồng)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: doctorRuleCtrl,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Hướng dẫn xử trí quên liều của bác sĩ/dược sĩ (tùy chọn)',
                    helperText: 'Chỉ nhập nguyên văn chỉ dẫn bác sĩ. Để trống sẽ dùng thông điệp an toàn mặc định.',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () async {
                          final x = await picker.pickImage(source: ImageSource.camera, imageQuality: 85);
                          if (x != null) setDlg(() => pillPhoto = File(x.path));
                        },
                        icon: const Icon(Icons.camera_alt),
                        label: Text(pillPhoto == null ? 'Chụp ảnh VIÊN thuốc' : 'Đã chụp viên ✓'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () async {
                    final x = await picker.pickImage(source: ImageSource.camera, imageQuality: 85);
                    if (x != null) setDlg(() => packPhoto = File(x.path));
                  },
                  icon: const Icon(Icons.photo_camera_back),
                  label: Text(packPhoto == null ? 'Chụp ảnh VỈ / LỌ thuốc (tùy chọn)' : 'Đã chụp vỉ/lọ ✓'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(ctx, false),
              child: const Text('Hủy'),
            ),
            ElevatedButton(
              onPressed: saving
                  ? null
                  : () async {
                      if (nameCtrl.text.trim().isEmpty || strengthCtrl.text.trim().isEmpty) {
                        setDlg(() => error = 'Cần nhập tên thuốc và hàm lượng.');
                        return;
                      }
                      setDlg(() {
                        saving = true;
                        error = null;
                      });
                      try {
                        String? pillKey;
                        String? pillSha;
                        String? packKey;
                        if (pillPhoto != null) {
                          final up = await api.uploadMedia(patientId, pillPhoto!, 'image/jpeg');
                          pillKey = up['key'] as String;
                          pillSha = up['sha256'] as String;
                        }
                        if (packPhoto != null) {
                          final up = await api.uploadMedia(patientId, packPhoto!, 'image/jpeg');
                          packKey = up['key'] as String;
                        }
                        await api.createMedication(patientId, {
                          'expectedScheduleVersion': expectedScheduleVersion,
                          'name': nameCtrl.text.trim(),
                          'dosageStrength': strengthCtrl.text.trim(),
                          'currentPillPhotoKey': pillKey,
                          'currentPillPhotoSha256': pillSha,
                          'currentPackPhotoKey': packKey,
                          'manufacturerBatchNote': batchCtrl.text.trim().isEmpty ? null : batchCtrl.text.trim(),
                          'mealRuleType': mealRule,
                          'mealOffsetMinutes': mealRule == 'NONE' ? 0 : mealOffset,
                          'missedDoseDoctorInstruction':
                              doctorRuleCtrl.text.trim().isEmpty ? null : doctorRuleCtrl.text.trim(),
                        });
                        if (ctx.mounted) Navigator.pop(ctx, true);
                      } catch (e) {
                        setDlg(() {
                          saving = false;
                          error = e.toString();
                        });
                      }
                    },
              child: saving
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Lưu thuốc'),
            ),
          ],
        ),
      ),
    );
    return created ?? false;
  }

  /// Enforces capturing a brand-new real pill photo before saving a generic/batch appearance change.
  static Future<bool> showAppearanceChangeDialog({
    required BuildContext context,
    required NeuroCareApiClient api,
    required String patientId,
    required String medicationId,
    required String medicationName,
    required int expectedScheduleVersion,
  }) async {
    final batchCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
    File? newPillPhoto;
    bool saving = false;
    String? error;
    final picker = ImagePicker();

    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text('Đổi hãng / lô thuốc: $medicationName'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'An toàn thuốc: Khi viên thuốc đổi màu/hình dạng (đổi hãng generic/lô mới), bắt buộc chụp ảnh viên thuốc MỚI và xác nhận trước khi áp dụng cho màn hình nhắc.',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 12),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(error!, style: const TextStyle(color: Colors.red, fontWeight: FontWeight.w700)),
                  ),
                ElevatedButton.icon(
                  onPressed: () async {
                    final x = await picker.pickImage(source: ImageSource.camera, imageQuality: 85);
                    if (x != null) setDlg(() => newPillPhoto = File(x.path));
                  },
                  icon: const Icon(Icons.camera_alt),
                  label: Text(newPillPhoto == null ? 'BẮT BUỘC: Chụp ảnh viên thuốc mới' : 'Đã chụp ảnh viên mới ✓'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: batchCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Tên hãng / lô mới (VD: Lô mới màu vàng nhạt)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: noteCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Ghi chú thay đổi',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: saving ? null : () => Navigator.pop(ctx, false), child: const Text('Hủy')),
            ElevatedButton(
              onPressed: (saving || newPillPhoto == null)
                  ? null
                  : () async {
                      if (batchCtrl.text.trim().isEmpty) {
                        setDlg(() => error = 'Vui lòng nhập tên hãng/lô mới.');
                        return;
                      }
                      setDlg(() {
                        saving = true;
                        error = null;
                      });
                      try {
                        final up = await api.uploadMedia(patientId, newPillPhoto!, 'image/jpeg');
                        await api.confirmAppearanceChange(patientId, medicationId, {
                          'expectedScheduleVersion': expectedScheduleVersion,
                          'newPillPhotoKey': up['key'],
                          'newPillPhotoSha256': up['sha256'],
                          'manufacturerBatchNote': batchCtrl.text.trim(),
                          'changeNote': noteCtrl.text.trim().isEmpty
                              ? 'Đổi hãng/hình dạng viên thuốc'
                              : noteCtrl.text.trim(),
                        });
                        if (ctx.mounted) Navigator.pop(ctx, true);
                      } catch (e) {
                        setDlg(() {
                          saving = false;
                          error = e.toString();
                        });
                      }
                    },
              child: const Text('Xác nhận đổi ảnh thuốc'),
            ),
          ],
        ),
      ),
    );
    return ok ?? false;
  }

  /// Creates/adds a Grouped Schedule Slot (1 Alarm for N medications) with built-in Caregiver Voice Recorder.
  static Future<bool> showAddScheduleGroupDialog({
    required BuildContext context,
    required NeuroCareApiClient api,
    required EncryptedLocalDb localDb,
    required String patientId,
    required int expectedScheduleVersion,
    required List<Map<String, dynamic>> medications,
    required List<Map<String, dynamic>> existingGroups,
  }) async {
    final labelCtrl = TextEditingController(text: 'Liều Sáng');
    TimeOfDay selectedTime = const TimeOfDay(hour: 8, minute: 0);
    final selectedMeds = <String, double>{};
    if (medications.isNotEmpty) {
      selectedMeds[medications.first['id'] as String] = 1.0;
    }

    final recorder = AudioRecorder();
    bool isRecording = false;
    String? recordedVoicePath;
    bool saving = false;
    String? error;

    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Thêm khung giờ gộp thuốc & Thu âm giọng nói'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(error!, style: const TextStyle(color: Colors.red, fontWeight: FontWeight.w700)),
                  ),
                TextField(
                  controller: labelCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Tên khung giờ (VD: Liều Sáng, Liều Trưa)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: () async {
                    final t = await showTimePicker(context: ctx, initialTime: selectedTime);
                    if (t != null) setDlg(() => selectedTime = t);
                  },
                  icon: const Icon(Icons.access_time),
                  label: Text(
                    'Giờ uống: ${selectedTime.hour.toString().padLeft(2, '0')}:${selectedTime.minute.toString().padLeft(2, '0')}',
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Chọn các thuốc uống cùng khung giờ này (1 chuông chung, xác nhận tách bạch từng viên):',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                ...medications.map((m) {
                  final id = m['id'] as String;
                  final checked = selectedMeds.containsKey(id);
                  final qty = selectedMeds[id] ?? 1.0;
                  return Row(
                    children: [
                      Checkbox(
                        value: checked,
                        onChanged: (v) {
                          setDlg(() {
                            if (v == true) {
                              selectedMeds[id] = 1.0;
                            } else {
                              selectedMeds.remove(id);
                            }
                          });
                        },
                      ),
                      Expanded(child: Text('${m['name']} ${m['dosage_strength']}')),
                      if (checked)
                        DropdownButton<double>(
                          value: qty,
                          items: const [
                            DropdownMenuItem(value: 0.5, child: Text('0.5 viên')),
                            DropdownMenuItem(value: 1.0, child: Text('1 viên')),
                            DropdownMenuItem(value: 1.5, child: Text('1.5 viên')),
                            DropdownMenuItem(value: 2.0, child: Text('2 viên')),
                          ],
                          onChanged: (v) => setDlg(() => selectedMeds[id] = v ?? 1.0),
                        ),
                    ],
                  );
                }),
                const Divider(height: 22),
                const Text(
                  'Thu âm giọng người thân phát cùng chuông nhắc (tùy chọn):',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                ElevatedButton.icon(
                  onPressed: () async {
                    if (!isRecording) {
                      if (await recorder.hasPermission()) {
                        final outPath = await localDb.mediaStore.buildRecordingOutputPath('voice');
                        await recorder.start(
                          const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000),
                          path: outPath,
                        );
                        setDlg(() {
                          isRecording = true;
                          recordedVoicePath = null;
                        });
                      } else {
                        setDlg(() => error = 'Chưa cấp quyền micro để thu âm giọng người thân.');
                      }
                    } else {
                      final path = await recorder.stop();
                      setDlg(() {
                        isRecording = false;
                        recordedVoicePath = path;
                      });
                    }
                  },
                  icon: Icon(isRecording ? Icons.stop_circle : Icons.mic),
                  label: Text(
                    isRecording
                        ? 'Đang thu âm... Chạm để DỪNG'
                        : (recordedVoicePath != null ? 'Đã thu âm xong ✓ (Chạm thu lại)' : 'Bắt đầu thu âm giọng người thân'),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving
                  ? null
                  : () async {
                      await recorder.dispose();
                      if (ctx.mounted) Navigator.pop(ctx, false);
                    },
              child: const Text('Hủy'),
            ),
            ElevatedButton(
              onPressed: saving
                  ? null
                  : () async {
                      if (selectedMeds.isEmpty) {
                        setDlg(() => error = 'Chọn ít nhất 1 thuốc trong khung giờ.');
                        return;
                      }
                      setDlg(() {
                        saving = true;
                        error = null;
                      });
                      try {
                        String? voiceKey;
                        String? voiceSha;
                        if (recordedVoicePath != null && File(recordedVoicePath!).existsSync()) {
                          final up = await api.uploadMedia(
                            patientId,
                            File(recordedVoicePath!),
                            'audio/mp4',
                          );
                          voiceKey = up['key'] as String;
                          voiceSha = up['sha256'] as String;
                        }

                        // Preserve existing groups and append this new slot cleanly
                        final allGroupsPayload = <Map<String, dynamic>>[];
                        for (final eg in existingGroups) {
                          final egItems = (eg['items'] as List<dynamic>? ?? [])
                              .cast<Map<String, dynamic>>();
                          if (egItems.isEmpty) continue;
                          allGroupsPayload.add({
                            'label': eg['label'],
                            'localTimeHhmm': eg['local_time_hhmm'],
                            'daysOfWeekMask': eg['days_of_week_mask'] ?? 127,
                            'voiceRecordingKey': eg['voice_recording_key'],
                            'voiceSha256': eg['voice_sha256'],
                            'escalationRepeatMinutes': eg['escalation_repeat_minutes'] ?? 10,
                            'items': egItems
                                .asMap()
                                .entries
                                .map((e) => {
                                      'medicationId': e.value['medication_id'],
                                      'pillQuantityDecimal':
                                          double.tryParse('${e.value['pill_quantity_decimal']}') ?? 1.0,
                                      'displayOrder': e.key,
                                    })
                                .toList(),
                          });
                        }

                        final hhmm =
                            '${selectedTime.hour.toString().padLeft(2, '0')}:${selectedTime.minute.toString().padLeft(2, '0')}';
                        allGroupsPayload.add({
                          'label': labelCtrl.text.trim(),
                          'localTimeHhmm': hhmm,
                          'daysOfWeekMask': 127,
                          'voiceRecordingKey': voiceKey,
                          'voiceSha256': voiceSha,
                          'escalationRepeatMinutes': 10,
                          'items': selectedMeds.entries
                              .toList()
                              .asMap()
                              .entries
                              .map((e) => {
                                    'medicationId': e.value.key,
                                    'pillQuantityDecimal': e.value.value,
                                    'displayOrder': e.key,
                                  })
                              .toList(),
                        });

                        await api.putSchedule(patientId, {
                          'expectedScheduleVersion': expectedScheduleVersion,
                          'groups': allGroupsPayload,
                        });
                        await recorder.dispose();
                        if (ctx.mounted) Navigator.pop(ctx, true);
                      } catch (e) {
                        setDlg(() {
                          saving = false;
                          error = e.toString();
                        });
                      }
                    },
              child: const Text('Lưu & Gửi đồng bộ lịch'),
            ),
          ],
        ),
      ),
    );
    return ok ?? false;
  }
}
