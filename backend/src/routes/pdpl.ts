import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { pool, withTransaction } from '../db/pool.js';
import { requirePatientMembership } from '../middleware/auth.js';
import { writeAuditLog } from '../services/AuditService.js';
import type { StorageProvider } from '../storage/StorageProvider.js';

const consentSchema = z.object({
  policyVersion: z.string().min(1),
  grantorCapacity: z.enum(['SELF', 'LEGAL_GUARDIAN_CAREGIVER']),
  consentScope: z.record(z.unknown()),
});

/**
 * Vietnam PDPL (Law 91/2025/QH15 & Decree 356/2025/ND-CP) data subject rights:
 * - Explicit consent recording
 * - Full personal & sensitive health data export (JSON)
 * - Permanent erasure of patient profile, media files, and device bindings
 */
export function createPdplRoutes(storage: StorageProvider) {
  return async function pdplRoutes(app: FastifyInstance): Promise<void> {
    app.post(
      '/v1/patients/:patientId/consents',
      { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
      async (req, reply) => {
        const { patientId } = req.params as { patientId: string };
        const parsed = consentSchema.safeParse(req.body);
        if (!parsed.success) return reply.code(400).send({ error: 'VALIDATION_ERROR' });
        const res = await pool.query(
          `INSERT INTO consent_records (
             patient_id, granted_by_user_id, grantor_capacity, policy_version, consent_scope_json
           ) VALUES ($1,$2,$3,$4,$5)
           RETURNING *`,
          [
            patientId,
            req.caregiver!.userId,
            parsed.data.grantorCapacity,
            parsed.data.policyVersion,
            JSON.stringify(parsed.data.consentScope),
          ],
        );
        return reply.code(201).send({ consent: res.rows[0] });
      },
    );

    // Export all personal/sensitive health data for patient (PRIMARY_CAREGIVER)
    app.get(
      '/v1/patients/:patientId/export',
      { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
      async (req) => {
        const { patientId } = req.params as { patientId: string };
        const [
          profile,
          devices,
          caregivers,
          medications,
          mediaVersions,
          scheduleGroups,
          doses,
          doseItems,
          incidents,
          clockAnomalies,
          symptoms,
          consents,
          auditLogs,
        ] = await Promise.all([
          pool.query(`SELECT * FROM patient_profiles WHERE id = $1`, [patientId]),
          pool.query(
            `SELECT id, device_name, manufacturer, platform, os_version, applied_schedule_version, last_seen_at_utc, clock_status
             FROM patient_devices WHERE patient_id = $1`,
            [patientId],
          ),
          pool.query(
            `SELECT cm.role, cm.status, cm.created_at, cm.revoked_at, u.full_name, u.email, u.phone
             FROM caregiver_memberships cm JOIN users u ON u.id = cm.user_id
             WHERE cm.patient_id = $1`,
            [patientId],
          ),
          pool.query(`SELECT * FROM medications WHERE patient_id = $1`, [patientId]),
          pool.query(
            `SELECT mmv.* FROM medication_media_versions mmv
             JOIN medications m ON m.id = mmv.medication_id
             WHERE m.patient_id = $1`,
            [patientId],
          ),
          pool.query(`SELECT * FROM schedule_groups WHERE patient_id = $1`, [patientId]),
          pool.query(`SELECT * FROM dose_instances WHERE patient_id = $1 ORDER BY scheduled_at_utc DESC`, [patientId]),
          pool.query(
            `SELECT dis.* FROM dose_item_statuses dis
             JOIN dose_instances di ON di.id = dis.dose_instance_id
             WHERE di.patient_id = $1`,
            [patientId],
          ),
          pool.query(`SELECT * FROM escalation_incidents WHERE patient_id = $1`, [patientId]),
          pool.query(`SELECT * FROM clock_anomaly_events WHERE patient_id = $1`, [patientId]),
          pool.query(`SELECT * FROM symptom_logs WHERE patient_id = $1`, [patientId]),
          pool.query(`SELECT * FROM consent_records WHERE patient_id = $1`, [patientId]),
          pool.query(`SELECT * FROM audit_logs WHERE patient_id = $1 ORDER BY created_at_utc DESC`, [patientId]),
        ]);

        await writeAuditLog({
          patientId,
          entityType: 'PDPL_EXPORT',
          entityId: patientId,
          action: 'FULL_PERSONAL_DATA_EXPORTED',
          actorUserId: req.caregiver!.userId,
          actorRole: 'PRIMARY_CAREGIVER',
        });

        return {
          exportedAtUtc: new Date().toISOString(),
          legalBasis: 'Luật Bảo vệ dữ liệu cá nhân số 91/2025/QH15',
          medicalDisclaimer:
            'NeuroCare Companion là công cụ hỗ trợ nhắc uống thuốc và ghi chép chăm sóc — không thay thế chẩn đoán hay chỉ định của bác sĩ.',
          patientProfile: profile.rows[0] ?? null,
          devices: devices.rows,
          caregivers: caregivers.rows,
          medications: medications.rows,
          medicationAppearanceHistory: mediaVersions.rows,
          scheduleGroups: scheduleGroups.rows,
          doseInstances: doses.rows,
          doseItems: doseItems.rows,
          escalationIncidents: incidents.rows,
          clockAnomalies: clockAnomalies.rows,
          symptomLogs: symptoms.rows,
          consentRecords: consents.rows,
          auditLogs: auditLogs.rows,
        };
      },
    );

    // Permanent deletion of patient data & media files (PRIMARY_CAREGIVER)
    app.delete(
      '/v1/patients/:patientId',
      { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
      async (req) => {
        const { patientId } = req.params as { patientId: string };

        await withTransaction(async (client) => {
          await writeAuditLog(
            {
              patientId,
              entityType: 'PATIENT_PROFILE',
              entityId: patientId,
              action: 'PDPL_PERMANENT_DATA_DELETION_EXECUTED',
              actorUserId: req.caregiver!.userId,
              actorRole: 'PRIMARY_CAREGIVER',
              reasonCode: 'PDPL_ERASURE_REQUEST',
            },
            client,
          );
          // Cascading delete removes patient_profiles, medications, schedules, doses, devices, memberships, consents, symptoms
          await client.query(`DELETE FROM patient_profiles WHERE id = $1`, [
            patientId,
          ]);
        });

        await storage.deleteNamespace(patientId);

        return {
          ok: true,
          deletedPatientId: patientId,
          message:
            'Đã xóa toàn bộ hồ sơ bệnh nhân, lịch thuốc, ảnh thuốc, file giọng nói và ngắt kết nối thiết bị.',
        };
      },
    );
  };
}
