import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';
import '../../core/models/models.dart';

/// Stores real pill photos and caregiver voice recordings strictly inside app-private
/// `context.filesDir` (getApplicationSupportDirectory) — uniform across Android 9 -> 16
/// with ZERO external storage permissions and directly readable by Kotlin AlarmRingtoneForegroundService.
class LocalMediaStore {
  Future<Directory> _ensureSubdir(String name) async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, name));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> savePillPhotoBytes(String mediaKey, List<int> bytes) async {
    final dir = await _ensureSubdir('pill_media');
    final safeName = sha256.convert(utf8.encode(mediaKey)).toString();
    final ext = p.extension(mediaKey).isNotEmpty ? p.extension(mediaKey) : '.jpg';
    final file = File(p.join(dir.path, '$safeName$ext'));
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  Future<String?> existingPillPhotoPath(String? mediaKey) async {
    if (mediaKey == null || mediaKey.isEmpty) return null;
    final dir = await _ensureSubdir('pill_media');
    final safeName = sha256.convert(utf8.encode(mediaKey)).toString();
    final ext = p.extension(mediaKey).isNotEmpty ? p.extension(mediaKey) : '.jpg';
    final file = File(p.join(dir.path, '$safeName$ext'));
    return await file.exists() ? file.path : null;
  }

  /// Stored at `filesDir/voice_reminders/<scheduleGroupId>.m4a` so Kotlin ForegroundService
  /// plays the exact caregiver voice on AudioAttributes.USAGE_ALARM!
  Future<File> saveVoiceForGroup(String scheduleGroupId, List<int> bytes) async {
    final dir = await _ensureSubdir('voice_reminders');
    final file = File(p.join(dir.path, '$scheduleGroupId.m4a'));
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  Future<String> buildRecordingOutputPath(String tag) async {
    final dir = await _ensureSubdir('voice_recordings_draft');
    return p.join(dir.path, '${tag}_${DateTime.now().millisecondsSinceEpoch}.m4a');
  }

  Future<String?> existingVoicePathForGroup(String scheduleGroupId) async {
    final dir = await _ensureSubdir('voice_reminders');
    final file = File(p.join(dir.path, '$scheduleGroupId.m4a'));
    return await file.exists() ? file.path : null;
  }
}

/// Real AES-256 SQLCipher encrypted local database backed by Android Keystore / iOS Keychain.
/// Local-first source of truth on the Patient Device so alarms & duplicate-dose lock work 100% offline.
class EncryptedLocalDb {
  static const _secure = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static const _kDbKey = 'neurocare_sqlcipher_key_v1';

  Database? _db;
  final LocalMediaStore mediaStore = LocalMediaStore();

  Future<String> _getOrCreateDbKey() async {
    var existing = await _secure.read(key: _kDbKey);
    if (existing != null && existing.length >= 32) return existing;
    final rand = Random.secure();
    final bytes = List<int>.generate(32, (_) => rand.nextInt(256));
    existing = base64Url.encode(bytes);
    await _secure.write(key: _kDbKey, value: existing);
    return existing;
  }

  Future<Database> get db async {
    if (_db != null && _db!.isOpen) return _db!;
    final dbDir = await getDatabasesPath();
    final path = p.join(dbDir, 'neurocare_encrypted.db');
    final key = await _getOrCreateDbKey();

    _db = await openDatabase(
      path,
      password: key,
      version: 1,
      onCreate: (database, version) async {
        await database.execute('''
          CREATE TABLE kv_store (
            k TEXT PRIMARY KEY,
            v TEXT NOT NULL
          )
        ''');

        await database.execute('''
          CREATE TABLE local_dose_instances (
            id TEXT PRIMARY KEY,
            schedule_group_id TEXT NOT NULL,
            slot_label TEXT NOT NULL,
            scheduled_at_utc TEXT NOT NULL,
            late_cutoff_at_utc TEXT NOT NULL,
            aggregate_status TEXT NOT NULL,
            voice_recording_key TEXT
          )
        ''');

        await database.execute('''
          CREATE TABLE local_dose_items (
            id TEXT PRIMARY KEY,
            dose_instance_id TEXT NOT NULL,
            medication_id TEXT NOT NULL,
            medication_name TEXT NOT NULL,
            dosage_strength TEXT NOT NULL,
            expected_qty REAL NOT NULL,
            status TEXT NOT NULL,
            actual_taken_at_utc TEXT,
            is_locked_for_patient INTEGER NOT NULL DEFAULT 0,
            pill_photo_key TEXT,
            pack_photo_key TEXT,
            meal_rule_type TEXT NOT NULL DEFAULT 'NONE',
            meal_offset_minutes INTEGER NOT NULL DEFAULT 0,
            missed_dose_doctor_instruction TEXT,
            appearance_changed_at TEXT,
            manufacturer_batch_note TEXT
          )
        ''');

        await database.execute('''
          CREATE TABLE sync_outbox (
            client_event_id TEXT PRIMARY KEY,
            payload_json TEXT NOT NULL,
            created_at_utc TEXT NOT NULL,
            retry_count INTEGER NOT NULL DEFAULT 0,
            status TEXT NOT NULL DEFAULT 'PENDING'
          )
        ''');

        await database.execute('''
          CREATE TABLE local_symptoms (
            id TEXT PRIMARY KEY,
            logged_at_utc TEXT NOT NULL,
            category TEXT NOT NULL,
            state_code TEXT NOT NULL,
            note TEXT
          )
        ''');
      },
    );
    return _db!;
  }

  Future<void> setKv(String key, String value) async {
    final d = await db;
    await d.insert(
      'kv_store',
      {'k': key, 'v': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<String?> getKv(String key) async {
    final d = await db;
    final rows = await d.query('kv_store', where: 'k = ?', whereArgs: [key]);
    if (rows.isEmpty) return null;
    return rows.first['v'] as String?;
  }

  Future<void> removeKv(String key) async {
    final d = await db;
    await d.delete('kv_store', where: 'k = ?', whereArgs: [key]);
  }

  // Salted SHA-256 Local Caregiver PIN stored in Keystore-backed encrypted DB
  Future<void> saveLocalCaregiverPin(String pin) async {
    final rand = Random.secure();
    final salt = base64Url.encode(List<int>.generate(16, (_) => rand.nextInt(256)));
    final hash = sha256.convert(utf8.encode('$salt:$pin')).toString();
    await setKv('caregiver_pin_salt', salt);
    await setKv('caregiver_pin_hash', hash);
  }

  Future<bool> hasLocalCaregiverPin() async {
    return (await getKv('caregiver_pin_hash')) != null;
  }

  Future<bool> verifyLocalCaregiverPin(String pin) async {
    final salt = await getKv('caregiver_pin_salt');
    final expected = await getKv('caregiver_pin_hash');
    if (salt == null || expected == null) return false;
    final actual = sha256.convert(utf8.encode('$salt:$pin')).toString();
    return actual == expected;
  }

  /// Stores full schedule & upcoming dose snapshot atomically, while preserving any
  /// offline-confirmed locks already queued in sync_outbox so local confirmations are NEVER lost!
  Future<void> saveScheduleSnapshot({
    required Map<String, dynamic> patientJson,
    required List<dynamic> groupsJson,
    required List<dynamic> upcomingDosesJson,
  }) async {
    final d = await db;

    // Build lookup of medication details by (scheduleGroupId, medicationId)
    final medMetaByKey = <String, Map<String, dynamic>>{};
    final voiceByGroupId = <String, String?>{};
    for (final g in groupsJson.cast<Map<String, dynamic>>()) {
      final gid = g['id'] as String;
      voiceByGroupId[gid] = g['voice_recording_key'] as String?;
      final items = (g['items'] as List<dynamic>? ?? []);
      for (final it in items.cast<Map<String, dynamic>>()) {
        medMetaByKey['$gid:${it['medication_id']}'] = it;
      }
    }

    await d.transaction((txn) async {
      await txn.insert(
        'kv_store',
        {'k': 'patient_profile_json', 'v': jsonEncode(patientJson)},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.insert(
        'kv_store',
        {'k': 'schedule_groups_json', 'v': jsonEncode(groupsJson)},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      // Remember locally locked items pending offline upload so we don't clobber them
      final existingLocked = await txn.query(
        'local_dose_items',
        where: 'is_locked_for_patient = 1',
      );
      final lockedMap = {
        for (final row in existingLocked)
          '${row['dose_instance_id']}:${row['medication_id']}': row,
      };

      await txn.delete('local_dose_instances');
      await txn.delete('local_dose_items');

      for (final dose in upcomingDosesJson.cast<Map<String, dynamic>>()) {
        final doseId = dose['id'] as String;
        final groupId = dose['schedule_group_id'] as String;
        await txn.insert('local_dose_instances', {
          'id': doseId,
          'schedule_group_id': groupId,
          'slot_label': dose['slot_label'] as String? ?? 'Liều thuốc',
          'scheduled_at_utc': dose['scheduled_at_utc'] as String,
          'late_cutoff_at_utc':
              dose['late_cutoff_at_utc'] as String? ?? dose['scheduled_at_utc'] as String,
          'aggregate_status': dose['aggregate_status'] as String? ?? 'PENDING',
          'voice_recording_key': voiceByGroupId[groupId],
        });

        final items = (dose['items'] as List<dynamic>? ?? []);
        for (final it in items.cast<Map<String, dynamic>>()) {
          final medId = it['medication_id'] as String;
          final meta = medMetaByKey['$groupId:$medId'] ?? const <String, dynamic>{};
          final serverStatus = it['status'] as String? ?? 'PENDING';
          final serverLocked = (it['is_locked_for_patient'] as bool?) ?? false;

          final localLockedRow = lockedMap['$doseId:$medId'];
          final preserveLocalOffline =
              serverStatus == 'PENDING' && localLockedRow != null;

          await txn.insert('local_dose_items', {
            'id': it['id'] as String,
            'dose_instance_id': doseId,
            'medication_id': medId,
            'medication_name': meta['medication_name'] as String? ?? 'Thuốc',
            'dosage_strength': meta['dosage_strength'] as String? ?? '',
            'expected_qty': double.tryParse('${it['expected_qty']}') ?? 1.0,
            'status': preserveLocalOffline
                ? (localLockedRow['status'] as String)
                : serverStatus,
            'actual_taken_at_utc': preserveLocalOffline
                ? (localLockedRow['actual_taken_at_utc'] as String?)
                : (it['actual_taken_at_utc'] as String?),
            'is_locked_for_patient':
                (preserveLocalOffline || serverLocked) ? 1 : 0,
            'pill_photo_key': meta['current_pill_photo_key'] as String?,
            'pack_photo_key': meta['current_pack_photo_key'] as String?,
            'meal_rule_type': meta['meal_rule_type'] as String? ?? 'NONE',
            'meal_offset_minutes': (meta['meal_offset_minutes'] as num?)?.toInt() ?? 0,
            'missed_dose_doctor_instruction':
                meta['missed_dose_doctor_instruction'] as String?,
            'appearance_changed_at': meta['appearance_changed_at'] as String?,
            'manufacturer_batch_note': meta['manufacturer_batch_note'] as String?,
          });
        }
      }
    });
  }

  Future<List<LocalDoseInstance>> loadLocalDoses() async {
    final d = await db;
    final doseRows = await d.query(
      'local_dose_instances',
      orderBy: 'scheduled_at_utc ASC',
    );
    final result = <LocalDoseInstance>[];
    for (final dr in doseRows) {
      final doseId = dr['id'] as String;
      final groupId = dr['schedule_group_id'] as String;
      final itemRows = await d.query(
        'local_dose_items',
        where: 'dose_instance_id = ?',
        whereArgs: [doseId],
      );
      final items = <LocalDoseItem>[];
      for (final ir in itemRows) {
        final pillKey = ir['pill_photo_key'] as String?;
        final packKey = ir['pack_photo_key'] as String?;
        items.add(
          LocalDoseItem(
            id: ir['id'] as String,
            doseInstanceId: doseId,
            medicationId: ir['medication_id'] as String,
            medicationName: ir['medication_name'] as String,
            dosageStrength: ir['dosage_strength'] as String,
            expectedQty: (ir['expected_qty'] as num).toDouble(),
            status: ir['status'] as String,
            actualTakenAtUtc: ir['actual_taken_at_utc'] != null
                ? DateTime.tryParse(ir['actual_taken_at_utc'] as String)?.toUtc()
                : null,
            isLockedForPatient: (ir['is_locked_for_patient'] as int) == 1,
            pillPhotoKey: pillKey,
            packPhotoKey: packKey,
            localPillPhotoPath: await mediaStore.existingPillPhotoPath(pillKey),
            localPackPhotoPath: await mediaStore.existingPillPhotoPath(packKey),
            mealRuleType: ir['meal_rule_type'] as String? ?? 'NONE',
            mealOffsetMinutes: (ir['meal_offset_minutes'] as int?) ?? 0,
            missedDoseDoctorInstruction:
                ir['missed_dose_doctor_instruction'] as String?,
            appearanceChangedAt: ir['appearance_changed_at'] != null
                ? DateTime.tryParse(ir['appearance_changed_at'] as String)?.toUtc()
                : null,
            manufacturerBatchNote: ir['manufacturer_batch_note'] as String?,
          ),
        );
      }

      result.add(
        LocalDoseInstance(
          id: doseId,
          scheduleGroupId: groupId,
          slotLabel: dr['slot_label'] as String,
          scheduledAtUtc: DateTime.parse(dr['scheduled_at_utc'] as String).toUtc(),
          lateCutoffAtUtc: DateTime.parse(dr['late_cutoff_at_utc'] as String).toUtc(),
          aggregateStatus: dr['aggregate_status'] as String,
          voiceRecordingKey: dr['voice_recording_key'] as String?,
          localVoicePath: await mediaStore.existingVoicePathForGroup(groupId),
          items: items,
        ),
      );
    }
    return result;
  }

  /// Locks the confirmed pill immediately in local encrypted SQLite (NO patient Undo!)
  /// and queues an idempotent offline sync event.
  Future<void> confirmDoseItemLocally({
    required String clientEventId,
    required String doseInstanceId,
    required String medicationId,
    required DateTime takenAtUtc,
    required bool isLateRecord,
  }) async {
    final d = await db;
    final status = isLateRecord ? 'TAKEN_LATE' : 'CONFIRMED_BY_PATIENT';
    final eventPayload = isLateRecord
        ? {
            'clientEventId': clientEventId,
            'eventType': 'DOSE_ITEM_TAKEN_LATE',
            'doseInstanceId': doseInstanceId,
            'medicationId': medicationId,
            'actualTakenAtUtc': takenAtUtc.toUtc().toIso8601String(),
          }
        : {
            'clientEventId': clientEventId,
            'eventType': 'DOSE_ITEM_CONFIRM',
            'doseInstanceId': doseInstanceId,
            'medicationId': medicationId,
            'confirmedAtUtc': takenAtUtc.toUtc().toIso8601String(),
          };

    await d.transaction((txn) async {
      await txn.update(
        'local_dose_items',
        {
          'status': status,
          'actual_taken_at_utc': takenAtUtc.toUtc().toIso8601String(),
          'is_locked_for_patient': 1,
        },
        where: 'dose_instance_id = ? AND medication_id = ?',
        whereArgs: [doseInstanceId, medicationId],
      );

      final remaining = await txn.query(
        'local_dose_items',
        where: 'dose_instance_id = ? AND is_locked_for_patient = 0',
        whereArgs: [doseInstanceId],
      );
      await txn.update(
        'local_dose_instances',
        {
          'aggregate_status': remaining.isEmpty
              ? (isLateRecord ? 'TAKEN_LATE' : 'CONFIRMED')
              : 'PARTIALLY_CONFIRMED',
        },
        where: 'id = ?',
        whereArgs: [doseInstanceId],
      );

      await txn.insert(
        'sync_outbox',
        {
          'client_event_id': clientEventId,
          'payload_json': jsonEncode(eventPayload),
          'created_at_utc': DateTime.now().toUtc().toIso8601String(),
          'retry_count': 0,
          'status': 'PENDING',
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  Future<void> enqueueOutboxEvent(
    String clientEventId,
    Map<String, dynamic> payload,
  ) async {
    final d = await db;
    await d.insert(
      'sync_outbox',
      {
        'client_event_id': clientEventId,
        'payload_json': jsonEncode(payload),
        'created_at_utc': DateTime.now().toUtc().toIso8601String(),
        'retry_count': 0,
        'status': 'PENDING',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<Map<String, dynamic>>> getPendingOutbox() async {
    final d = await db;
    return d.query(
      'sync_outbox',
      where: "status = 'PENDING'",
      orderBy: 'created_at_utc ASC',
      limit: 50,
    );
  }

  Future<void> markOutboxProcessed(List<String> eventIds) async {
    if (eventIds.isEmpty) return;
    final d = await db;
    final placeholders = List.filled(eventIds.length, '?').join(',');
    await d.delete(
      'sync_outbox',
      where: 'client_event_id IN ($placeholders)',
      whereArgs: eventIds,
    );
  }

  Future<int> pendingOutboxCount() async {
    final d = await db;
    final res = await d.rawQuery(
      "SELECT COUNT(*) AS cnt FROM sync_outbox WHERE status = 'PENDING'",
    );
    return (res.first['cnt'] as int?) ?? 0;
  }

  Future<void> saveLocalSymptom({
    required String clientEventId,
    required String category,
    required String stateCode,
    String? note,
  }) async {
    final d = await db;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await d.transaction((txn) async {
      await txn.insert('local_symptoms', {
        'id': clientEventId,
        'logged_at_utc': nowIso,
        'category': category,
        'state_code': stateCode,
        'note': note,
      });
      await txn.insert('sync_outbox', {
        'client_event_id': clientEventId,
        'payload_json': jsonEncode({
          'clientEventId': clientEventId,
          'eventType': 'SYMPTOM_LOG',
          'loggedAtUtc': nowIso,
          'category': category,
          'stateCode': stateCode,
          'note': note,
        }),
        'created_at_utc': nowIso,
        'retry_count': 0,
        'status': 'PENDING',
      });
    });
  }

  Future<void> wipeAllLocalData() async {
    final d = await db;
    await d.delete('kv_store');
    await d.delete('local_dose_instances');
    await d.delete('local_dose_items');
    await d.delete('sync_outbox');
    await d.delete('local_symptoms');
  }
}
