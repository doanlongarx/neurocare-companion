import path from 'node:path';
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { pool, withTransaction } from '../db/pool.js';
import {
  requirePatientDeviceAuth,
  requirePatientMembership,
} from '../middleware/auth.js';
import { writeAuditLog } from '../services/AuditService.js';
import type { StorageProvider } from '../storage/StorageProvider.js';

const createMedicationSchema = z.object({
  expectedScheduleVersion: z.number().int().min(1),
  name: z.string().min(1).max(150),
  dosageStrength: z.string().min(1).max(80),
  formType: z.string().default('VIEN_NEN'),
  currentPillPhotoKey: z.string().min(1).nullable().optional(),
  currentPillPhotoSha256: z.string().nullable().optional(),
  currentPackPhotoKey: z.string().nullable().optional(),
  manufacturerBatchNote: z.string().max(200).nullable().optional(),
  mealRuleType: z
    .enum(['NONE', 'BEFORE_MEAL', 'AFTER_MEAL', 'AVOID_HIGH_PROTEIN_WINDOW'])
    .default('NONE'),
  mealOffsetMinutes: z.number().int().min(0).max(180).default(0),
  missedDoseDoctorInstruction: z.string().max(1000).nullable().optional(),
});

const appearanceChangeSchema = z.object({
  expectedScheduleVersion: z.number().int().min(1),
  newPillPhotoKey: z.string().min(3, 'Bắt buộc chụp ảnh viên thuốc mới khi đổi hãng/lô thuốc.'),
  newPillPhotoSha256: z.string().min(16),
  newPackPhotoKey: z.string().nullable().optional(),
  manufacturerBatchNote: z.string().min(1).max(200),
  changeNote: z.string().max(500).default('Đổi hình dạng/màu sắc viên thuốc'),
});

export function createMedicationRoutes(storage: StorageProvider) {
  return async function medicationRoutes(app: FastifyInstance): Promise<void> {
    // Upload real pill photo / blister photo / caregiver voice audio (PRIMARY_CAREGIVER)
    app.post(
      '/v1/patients/:patientId/media/upload',
      { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
      async (req, reply) => {
        const { patientId } = req.params as { patientId: string };
        const file = await req.file();
        if (!file) {
          return reply.code(400).send({
            error: 'MISSING_FILE',
            message: 'Thiếu tệp ảnh hoặc âm thanh.',
          });
        }
        const buffer = await file.toBuffer();
        if (buffer.length === 0 || buffer.length > 15 * 1024 * 1024) {
          return reply.code(400).send({
            error: 'INVALID_FILE_SIZE',
            message: 'Tệp phải lớn hơn 0 byte và nhỏ hơn 15 MB.',
          });
        }
        const ext = path
          .extname(file.filename || '.bin')
          .replace('.', '')
          .toLowerCase();
        const saved = await storage.save(patientId, ext || 'jpg', file.mimetype, buffer);
        return reply.code(201).send(saved);
      },
    );

    // Authorized media download (Caregiver OR paired Patient Device)
    app.get('/v1/patients/:patientId/media/*', async (req, reply) => {
      const params = req.params as { patientId: string; '*': string };
      const patientId = params.patientId;
      const wildcard = params['*'];

      // Support either Patient Device headers or Caregiver Bearer JWT
      if (req.headers['x-device-id'] && req.headers['x-device-token']) {
        await requirePatientDeviceAuth(req, reply);
        if (reply.sent) return;
        if (req.patientDevice!.patientId !== patientId) {
          return reply.code(403).send({ error: 'FORBIDDEN_DEVICE_SCOPE' });
        }
      } else {
        await requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER'])(
          req,
          reply,
        );
        if (reply.sent) return;
      }

      // Ensure requested key stays scoped to this patientId namespace
      const key = wildcard.startsWith(`${patientId}/`)
        ? wildcard
        : `${patientId}/${wildcard}`;
      const found = await storage.read(key);
      if (!found) {
        return reply.code(404).send({ error: 'MEDIA_NOT_FOUND' });
      }
      return reply.type(found.mimeType).send(found.data);
    });

    // List medications for a patient
    app.get(
      '/v1/patients/:patientId/medications',
      { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
      async (req) => {
        const { patientId } = req.params as { patientId: string };
        const res = await pool.query(
          `SELECT * FROM medications
           WHERE patient_id = $1 AND is_archived = FALSE
           ORDER BY created_at ASC`,
          [patientId],
        );
        return { medications: res.rows };
      },
    );

    // Create medication (online-only + optimistic lock)
    app.post(
      '/v1/patients/:patientId/medications',
      { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
      async (req, reply) => {
        const { patientId } = req.params as { patientId: string };
        const parsed = createMedicationSchema.safeParse(req.body);
        if (!parsed.success) {
          return reply.code(400).send({
            error: 'VALIDATION_ERROR',
            details: parsed.error.flatten(),
          });
        }
        const d = parsed.data;

        const outcome = await withTransaction(async (client) => {
          const verRes = await client.query<{
            schedule_version: number;
            last_schedule_editor_name: string | null;
          }>(
            `UPDATE patient_profiles
             SET schedule_version = schedule_version + 1,
                 last_schedule_editor_name = $3,
                 updated_at = NOW()
             WHERE id = $1 AND schedule_version = $2 AND deleted_at IS NULL
             RETURNING schedule_version, last_schedule_editor_name`,
            [patientId, d.expectedScheduleVersion, req.caregiver!.fullName],
          );

          if (verRes.rowCount === 0) {
            const cur = await client.query<{
              schedule_version: number;
              last_schedule_editor_name: string | null;
            }>(
              `SELECT schedule_version, last_schedule_editor_name
               FROM patient_profiles WHERE id = $1`,
              [patientId],
            );
            return {
              conflict: true as const,
              currentVersion: cur.rows[0]?.schedule_version ?? 0,
              lastEditor: cur.rows[0]?.last_schedule_editor_name ?? null,
            };
          }

          const medRes = await client.query(
            `INSERT INTO medications (
               patient_id, name, dosage_strength, form_type,
               current_pill_photo_key, current_pill_photo_sha256, current_pack_photo_key,
               manufacturer_batch_note, meal_rule_type, meal_offset_minutes,
               missed_dose_doctor_instruction, instruction_updated_by, instruction_updated_at
             ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
             RETURNING *`,
            [
              patientId,
              d.name.trim(),
              d.dosageStrength.trim(),
              d.formType,
              d.currentPillPhotoKey ?? null,
              d.currentPillPhotoSha256 ?? null,
              d.currentPackPhotoKey ?? null,
              d.manufacturerBatchNote ?? null,
              d.mealRuleType,
              d.mealOffsetMinutes,
              d.missedDoseDoctorInstruction ?? null,
              d.missedDoseDoctorInstruction ? req.caregiver!.userId : null,
              d.missedDoseDoctorInstruction ? new Date() : null,
            ],
          );
          const med = medRes.rows[0];

          if (d.currentPillPhotoKey && d.currentPillPhotoSha256) {
            await client.query(
              `INSERT INTO medication_media_versions (
                 medication_id, appearance_version, pill_photo_key, pill_photo_sha256,
                 pack_photo_key, manufacturer_batch_note, change_note, confirmed_by_caregiver_id
               ) VALUES ($1, 1, $2, $3, $4, $5, 'Ảnh thuốc ban đầu', $6)`,
              [
                med.id,
                d.currentPillPhotoKey,
                d.currentPillPhotoSha256,
                d.currentPackPhotoKey ?? null,
                d.manufacturerBatchNote ?? null,
                req.caregiver!.userId,
              ],
            );
          }

          await writeAuditLog(
            {
              patientId,
              entityType: 'MEDICATION',
              entityId: med.id,
              action: 'MEDICATION_CREATED',
              actorUserId: req.caregiver!.userId,
              actorRole: 'PRIMARY_CAREGIVER',
              newValue: {
                name: d.name,
                dosageStrength: d.dosageStrength,
                mealRuleType: d.mealRuleType,
                hasDoctorMissedDoseRule: Boolean(d.missedDoseDoctorInstruction),
              },
            },
            client,
          );

          return {
            conflict: false as const,
            medication: med,
            newScheduleVersion: verRes.rows[0].schedule_version,
          };
        });

        if (outcome.conflict) {
          return reply.code(409).send({
            error: 'SCHEDULE_CONFLICT',
            message: `Lịch/hồ sơ thuốc vừa được ${outcome.lastEditor ?? 'người chăm sóc khác'} cập nhật lên phiên bản v${outcome.currentVersion}. Vui lòng tải lại trước khi lưu.`,
            currentScheduleVersion: outcome.currentVersion,
            lastEditorName: outcome.lastEditor,
          });
        }

        return reply.code(201).send(outcome);
      },
    );

    // Mandatory new real pill photo confirmation when changing manufacturer/batch/pill shape
    app.post(
      '/v1/patients/:patientId/medications/:medicationId/appearance-change',
      { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
      async (req, reply) => {
        const { patientId, medicationId } = req.params as {
          patientId: string;
          medicationId: string;
        };
        const parsed = appearanceChangeSchema.safeParse(req.body);
        if (!parsed.success) {
          return reply.code(400).send({
            error: 'NEW_PILL_PHOTO_REQUIRED',
            message:
              'Khi đổi hãng/lô thuốc có thay đổi hình dạng hoặc màu sắc viên, bắt buộc chụp và xác nhận ảnh viên thuốc mới trước khi áp dụng.',
            details: parsed.error.flatten(),
          });
        }
        const d = parsed.data;

        const outcome = await withTransaction(async (client) => {
          const existing = await client.query<{
            id: string;
            active_appearance_version: number;
            current_pill_photo_key: string | null;
            current_pill_photo_sha256: string | null;
          }>(
            `SELECT id, active_appearance_version, current_pill_photo_key, current_pill_photo_sha256
             FROM medications
             WHERE id = $1 AND patient_id = $2 AND is_archived = FALSE`,
            [medicationId, patientId],
          );
          if (existing.rowCount === 0) {
            return { notFound: true as const };
          }
          const prev = existing.rows[0];
          if (
            prev.current_pill_photo_sha256 &&
            prev.current_pill_photo_sha256 === d.newPillPhotoSha256
          ) {
            return { samePhoto: true as const };
          }

          const verRes = await client.query<{ schedule_version: number }>(
            `UPDATE patient_profiles
             SET schedule_version = schedule_version + 1,
                 last_schedule_editor_name = $3,
                 updated_at = NOW()
             WHERE id = $1 AND schedule_version = $2
             RETURNING schedule_version`,
            [patientId, d.expectedScheduleVersion, req.caregiver!.fullName],
          );
          if (verRes.rowCount === 0) {
            return { conflict: true as const };
          }

          const nextAppearanceVer = prev.active_appearance_version + 1;
          const updatedMed = await client.query(
            `UPDATE medications
             SET active_appearance_version = $3,
                 current_pill_photo_key = $4,
                 current_pill_photo_sha256 = $5,
                 current_pack_photo_key = COALESCE($6, current_pack_photo_key),
                 manufacturer_batch_note = $7,
                 appearance_changed_at = NOW(),
                 updated_at = NOW()
             WHERE id = $1 AND patient_id = $2
             RETURNING *`,
            [
              medicationId,
              patientId,
              nextAppearanceVer,
              d.newPillPhotoKey,
              d.newPillPhotoSha256,
              d.newPackPhotoKey ?? null,
              d.manufacturerBatchNote,
            ],
          );

          await client.query(
            `INSERT INTO medication_media_versions (
               medication_id, appearance_version, pill_photo_key, pill_photo_sha256,
               pack_photo_key, manufacturer_batch_note, change_note, confirmed_by_caregiver_id
             ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)`,
            [
              medicationId,
              nextAppearanceVer,
              d.newPillPhotoKey,
              d.newPillPhotoSha256,
              d.newPackPhotoKey ?? null,
              d.manufacturerBatchNote,
              d.changeNote,
              req.caregiver!.userId,
            ],
          );

          await writeAuditLog(
            {
              patientId,
              entityType: 'MEDICATION_APPEARANCE',
              entityId: medicationId,
              action: 'PILL_APPEARANCE_CHANGED_AND_CONFIRMED',
              actorUserId: req.caregiver!.userId,
              actorRole: 'PRIMARY_CAREGIVER',
              oldValue: {
                appearanceVersion: prev.active_appearance_version,
                pillPhotoKey: prev.current_pill_photo_key,
              },
              newValue: {
                appearanceVersion: nextAppearanceVer,
                pillPhotoKey: d.newPillPhotoKey,
                manufacturerBatchNote: d.manufacturerBatchNote,
              },
              reasonNote: d.changeNote,
            },
            client,
          );

          return {
            ok: true as const,
            medication: updatedMed.rows[0],
            newScheduleVersion: verRes.rows[0].schedule_version,
          };
        });

        if ('notFound' in outcome) {
          return reply.code(404).send({ error: 'MEDICATION_NOT_FOUND' });
        }
        if ('samePhoto' in outcome) {
          return reply.code(400).send({
            error: 'DUPLICATE_PILL_PHOTO',
            message: 'Ảnh mới trùng với ảnh viên thuốc cũ. Vui lòng chụp ảnh viên thuốc mới thực tế.',
          });
        }
        if ('conflict' in outcome) {
          return reply.code(409).send({ error: 'SCHEDULE_CONFLICT' });
        }
        return outcome;
      },
    );
  };
}
