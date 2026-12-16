import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { config } from '../config.js';
import { pool, withTransaction } from '../db/pool.js';
import { requirePatientMembership } from '../middleware/auth.js';
import { writeAuditLog } from '../services/AuditService.js';
import {
  generateUpcomingDosesForPatient,
  isValidTimeZone,
} from '../services/DoseGeneratorService.js';
import { pushDispatcher } from '../services/PushDispatcher.js';

const claimSchema = z.object({
  actionLabel: z.string().min(2).max(120).default('Tôi đang gọi kiểm tra'),
  forceTakeover: z.boolean().default(false),
});

const resolveSchema = z.object({
  resolutionType: z
    .enum(['ASSISTED_DOSE', 'CONFIRMED_VIA_CALL', 'FALSE_ALARM', 'OTHER'])
    .default('ASSISTED_DOSE'),
  note: z.string().max(400).optional(),
});

const clockDecisionSchema = z.object({
  decision: z.enum(['KEPT_OLD_TZ', 'APPLIED_NEW_TZ']),
  note: z.string().max(300).optional(),
});

const symptomSchema = z.object({
  loggedAtUtc: z.string().datetime().optional(),
  category: z.enum(['PD_MOTOR', 'AD_BEHAVIOR_SLEEP']),
  stateCode: z.enum([
    'ON',
    'OFF',
    'DYSKINESIA',
    'CALM',
    'RESTLESS_SUNDOWNING',
    'POOR_SLEEP',
  ]),
  note: z.string().max(400).nullable().optional(),
});

export async function incidentsAndClockRoutes(
  app: FastifyInstance,
): Promise<void> {
  // List escalation incidents for multi-caregiver dashboard
  app.get(
    '/v1/patients/:patientId/incidents',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const res = await pool.query(
        `SELECT ei.*, di.slot_label, di.scheduled_at_utc, di.aggregate_status, di.needs_conflict_review
         FROM escalation_incidents ei
         JOIN dose_instances di ON di.id = ei.dose_instance_id
         WHERE ei.patient_id = $1
         ORDER BY CASE WHEN ei.status IN ('OPEN', 'REOPENED', 'CLAIMED') THEN 0 ELSE 1 END,
                  ei.created_at DESC
         LIMIT 50`,
        [patientId],
      );
      return { incidents: res.rows };
    },
  );

  // SCENARIO 1: Atomic multi-caregiver alert claiming ("Tôi đang gọi kiểm tra") to prevent call flood
  app.post(
    '/v1/patients/:patientId/incidents/:incidentId/claim',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req, reply) => {
      const { patientId, incidentId } = req.params as {
        patientId: string;
        incidentId: string;
      };
      const parsed = claimSchema.safeParse(req.body ?? {});
      if (!parsed.success) return reply.code(400).send({ error: 'VALIDATION_ERROR' });

      const expiresAt = new Date(
        Date.now() + config.incidentClaimTtlMinutes * 60_000,
      );

      const outcome = await withTransaction(async (client) => {
        const cur = await client.query<{
          id: string;
          status: string;
          claimed_by_user_id: string | null;
          claimed_by_name: string | null;
          claimed_at_utc: Date | null;
        }>(
          `SELECT id, status, claimed_by_user_id, claimed_by_name, claimed_at_utc
           FROM escalation_incidents
           WHERE id = $1 AND patient_id = $2
           FOR UPDATE`,
          [incidentId, patientId],
        );
        if (cur.rowCount === 0) return { notFound: true as const };
        const row = cur.rows[0];

        if (row.status === 'RESOLVED') {
          return { alreadyResolved: true as const };
        }
        if (
          row.status === 'CLAIMED' &&
          row.claimed_by_user_id !== req.caregiver!.userId &&
          !parsed.data.forceTakeover
        ) {
          return {
            alreadyClaimed: true as const,
            claimedByName: row.claimed_by_name,
            claimedAtUtc: row.claimed_at_utc,
          };
        }

        const upd = await client.query(
          `UPDATE escalation_incidents
           SET status = 'CLAIMED',
               claimed_by_user_id = $2,
               claimed_by_name = $3,
               claimed_at_utc = NOW(),
               claim_action_label = $4,
               claim_expires_at_utc = $5,
               updated_at = NOW()
           WHERE id = $1
           RETURNING *`,
          [
            incidentId,
            req.caregiver!.userId,
            req.caregiver!.fullName,
            parsed.data.actionLabel,
            expiresAt,
          ],
        );

        await writeAuditLog(
          {
            patientId,
            entityType: 'ESCALATION_INCIDENT',
            entityId: incidentId,
            action: 'INCIDENT_CLAIMED_BY_CAREGIVER',
            actorUserId: req.caregiver!.userId,
            actorRole: req.membership!.role,
            newValue: {
              claimedBy: req.caregiver!.fullName,
              actionLabel: parsed.data.actionLabel,
            },
          },
          client,
        );

        return { ok: true as const, incident: upd.rows[0] };
      });

      if ('notFound' in outcome) return reply.code(404).send({ error: 'INCIDENT_NOT_FOUND' });
      if ('alreadyResolved' in outcome) {
        return reply.code(409).send({
          error: 'INCIDENT_ALREADY_RESOLVED',
          message: 'Cảnh báo này đã được xử lý xong.',
        });
      }
      if ('alreadyClaimed' in outcome) {
        return reply.code(409).send({
          error: 'INCIDENT_ALREADY_CLAIMED',
          message: `${outcome.claimedByName} đang gọi kiểm tra — vui lòng chờ để tránh gọi dồn dập cho người bệnh.`,
          claimedByName: outcome.claimedByName,
          claimedAtUtc: outcome.claimedAtUtc,
        });
      }

      await pushDispatcher.notifyCaregivers({
        patientId,
        eventType: 'INCIDENT_CLAIMED',
        title: `${req.caregiver!.fullName} đang gọi kiểm tra`,
        body: `${req.caregiver!.fullName} vừa bấm "${parsed.data.actionLabel}". Vui lòng chờ trước khi gọi thêm để tránh làm người bệnh hoang mang.`,
        excludeUserId: req.caregiver!.userId,
        data: { incidentId },
      });

      return { incident: outcome.incident };
    },
  );

  // Resolve an escalation incident ("Đã hỗ trợ uống")
  app.post(
    '/v1/patients/:patientId/incidents/:incidentId/resolve',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req, reply) => {
      const { patientId, incidentId } = req.params as {
        patientId: string;
        incidentId: string;
      };
      const parsed = resolveSchema.safeParse(req.body ?? {});
      if (!parsed.success) return reply.code(400).send({ error: 'VALIDATION_ERROR' });

      const upd = await pool.query(
        `UPDATE escalation_incidents
         SET status = 'RESOLVED',
             resolved_by_user_id = $3,
             resolved_at_utc = NOW(),
             resolution_type = $4,
             updated_at = NOW()
         WHERE id = $1 AND patient_id = $2
         RETURNING *`,
        [
          incidentId,
          patientId,
          req.caregiver!.userId,
          parsed.data.resolutionType,
        ],
      );
      if (upd.rowCount === 0) {
        return reply.code(404).send({ error: 'INCIDENT_NOT_FOUND' });
      }

      await writeAuditLog({
        patientId,
        entityType: 'ESCALATION_INCIDENT',
        entityId: incidentId,
        action: 'INCIDENT_RESOLVED_BY_CAREGIVER',
        actorUserId: req.caregiver!.userId,
        actorRole: req.membership!.role,
        newValue: parsed.data,
      });

      await pushDispatcher.notifyCaregivers({
        patientId,
        eventType: 'INCIDENT_RESOLVED',
        title: 'Đã hoàn tất kiểm tra cảnh báo',
        body: `${req.caregiver!.fullName} đã xác nhận xử lý xong cảnh báo (${parsed.data.resolutionType}).`,
        excludeUserId: req.caregiver!.userId,
        data: { incidentId },
      });

      return { incident: upd.rows[0] };
    },
  );

  // Notification REST inbox with unreadCount (used for in-app Notification Center & FCM pull refresh)
  app.get(
    '/v1/patients/:patientId/notifications',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const [res, unreadRes] = await Promise.all([
        pool.query(
          `SELECT id, channel, event_type, title, body, data_json, delivery_status, created_at, read_at
           FROM watchdog_notifications
           WHERE patient_id = $1 AND recipient_user_id = $2
           ORDER BY created_at DESC
           LIMIT 60`,
          [patientId, req.caregiver!.userId],
        ),
        pool.query<{ cnt: string }>(
          `SELECT COUNT(*) AS cnt
           FROM watchdog_notifications
           WHERE patient_id = $1 AND recipient_user_id = $2 AND read_at IS NULL`,
          [patientId, req.caregiver!.userId],
        ),
      ]);
      return {
        unreadCount: Number(unreadRes.rows[0]?.cnt ?? 0),
        notifications: res.rows,
      };
    },
  );

  app.post(
    '/v1/patients/:patientId/notifications/:notificationId/read',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId, notificationId } = req.params as {
        patientId: string;
        notificationId: string;
      };
      await pool.query(
        `UPDATE watchdog_notifications
         SET read_at = COALESCE(read_at, NOW())
         WHERE id = $1 AND patient_id = $2 AND recipient_user_id = $3`,
        [notificationId, patientId, req.caregiver!.userId],
      );
      return { ok: true };
    },
  );

  app.post(
    '/v1/patients/:patientId/notifications/read-all',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const upd = await pool.query(
        `UPDATE watchdog_notifications
         SET read_at = NOW()
         WHERE patient_id = $1 AND recipient_user_id = $2 AND read_at IS NULL`,
        [patientId, req.caregiver!.userId],
      );
      return { ok: true, markedReadCount: upd.rowCount ?? 0 };
    },
  );

  // SCENARIO 5: List clock / timezone anomaly events
  app.get(
    '/v1/patients/:patientId/clock-anomalies',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const res = await pool.query(
        `SELECT * FROM clock_anomaly_events
         WHERE patient_id = $1
         ORDER BY created_at DESC
         LIMIT 30`,
        [patientId],
      );
      return { anomalies: res.rows };
    },
  );

  // SCENARIO 5: Primary Caregiver decides KEPT_OLD_TZ vs APPLIED_NEW_TZ (NEVER auto-shifted!)
  app.post(
    '/v1/patients/:patientId/clock-anomalies/:anomalyId/decide',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
    async (req, reply) => {
      const { patientId, anomalyId } = req.params as {
        patientId: string;
        anomalyId: string;
      };
      const parsed = clockDecisionSchema.safeParse(req.body);
      if (!parsed.success) return reply.code(400).send({ error: 'VALIDATION_ERROR' });

      const outcome = await withTransaction(async (client) => {
        const cur = await client.query<{
          id: string;
          patient_device_id: string;
          previous_tz: string;
          detected_tz: string;
          status: string;
        }>(
          `SELECT id, patient_device_id, previous_tz, detected_tz, status
           FROM clock_anomaly_events
           WHERE id = $1 AND patient_id = $2
           FOR UPDATE`,
          [anomalyId, patientId],
        );
        if (cur.rowCount === 0) return null;
        const row = cur.rows[0];

        await client.query(
          `UPDATE clock_anomaly_events
           SET status = $2, decided_by = $3, decided_at_utc = NOW()
           WHERE id = $1`,
          [anomalyId, parsed.data.decision, req.caregiver!.userId],
        );

        await client.query(
          `UPDATE patient_devices SET clock_status = 'NORMAL', updated_at = NOW()
           WHERE id = $1`,
          [row.patient_device_id],
        );

        let newScheduleVersion: number | null = null;
        if (parsed.data.decision === 'APPLIED_NEW_TZ') {
          const targetTz = isValidTimeZone(row.detected_tz)
            ? row.detected_tz
            : row.previous_tz;
          const verRes = await client.query<{ schedule_version: number }>(
            `UPDATE patient_profiles
             SET canonical_timezone_id = $2,
                 schedule_version = schedule_version + 1,
                 last_schedule_editor_name = $3,
                 updated_at = NOW()
             WHERE id = $1
             RETURNING schedule_version`,
            [patientId, targetTz, req.caregiver!.fullName],
          );
          newScheduleVersion = verRes.rows[0].schedule_version;

          await client.query(
            `DELETE FROM dose_instances
             WHERE patient_id = $1 AND aggregate_status = 'PENDING' AND scheduled_at_utc > NOW()`,
            [patientId],
          );
          await generateUpcomingDosesForPatient(patientId, 2, client);

          await client.query(
            `UPDATE schedule_sync_deployments
             SET status = 'SUPERSEDED'
             WHERE patient_id = $1 AND status IN ('PENDING_APPLY', 'APPLY_OVERDUE')`,
            [patientId],
          );

          await client.query(
            `INSERT INTO schedule_sync_deployments (
               patient_id, patient_device_id, target_version, status,
               created_by, ack_deadline_at_utc
             ) VALUES ($1,$2,$3,'PENDING_APPLY',$4, NOW() + ($5 || ' minutes')::interval)`,
            [
              patientId,
              row.patient_device_id,
              newScheduleVersion,
              req.caregiver!.userId,
              config.scheduleAckDeadlineMinutes,
            ],
          );
        }

        await writeAuditLog(
          {
            patientId,
            entityType: 'CLOCK_ANOMALY',
            entityId: anomalyId,
            action: `CLOCK_ANOMALY_${parsed.data.decision}`,
            actorUserId: req.caregiver!.userId,
            actorRole: 'PRIMARY_CAREGIVER',
            oldValue: { canonicalTimezone: row.previous_tz },
            newValue: {
              decision: parsed.data.decision,
              detectedTimezone: row.detected_tz,
              newScheduleVersion,
            },
            reasonNote: parsed.data.note ?? null,
          },
          client,
        );

        return {
          decision: parsed.data.decision,
          patientDeviceId: row.patient_device_id,
          newScheduleVersion,
        };
      });

      if (!outcome) return reply.code(404).send({ error: 'ANOMALY_NOT_FOUND' });

      if (outcome.newScheduleVersion) {
        await pushDispatcher.sendDataPushToPatientDevice({
          patientId,
          patientDeviceId: outcome.patientDeviceId,
          eventType: 'SYNC_SCHEDULE',
          data: { targetVersion: String(outcome.newScheduleVersion) },
        });
      }

      return { ok: true, ...outcome };
    },
  );

  // Immutable Audit Logs viewer
  app.get(
    '/v1/patients/:patientId/audit-logs',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const res = await pool.query(
        `SELECT al.*, u.full_name AS actor_name
         FROM audit_logs al
         LEFT JOIN users u ON u.id = al.actor_user_id
         WHERE al.patient_id = $1
         ORDER BY al.created_at_utc DESC
         LIMIT 100`,
        [patientId],
      );
      return { auditLogs: res.rows };
    },
  );

  // Simple 1-Tap Symptom Logs
  app.get(
    '/v1/patients/:patientId/symptoms',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const res = await pool.query(
        `SELECT * FROM symptom_logs
         WHERE patient_id = $1
         ORDER BY logged_at_utc DESC
         LIMIT 100`,
        [patientId],
      );
      return { symptoms: res.rows };
    },
  );

  app.post(
    '/v1/patients/:patientId/symptoms',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req, reply) => {
      const { patientId } = req.params as { patientId: string };
      const parsed = symptomSchema.safeParse(req.body);
      if (!parsed.success) return reply.code(400).send({ error: 'VALIDATION_ERROR' });
      const res = await pool.query(
        `INSERT INTO symptom_logs (patient_id, logged_at_utc, category, state_code, note, logged_by_role)
         VALUES ($1,$2,$3,$4,$5,$6)
         RETURNING *`,
        [
          patientId,
          parsed.data.loggedAtUtc ?? new Date().toISOString(),
          parsed.data.category,
          parsed.data.stateCode,
          parsed.data.note ?? null,
          req.membership!.role,
        ],
      );
      return reply.code(201).send({ symptom: res.rows[0] });
    },
  );
}
