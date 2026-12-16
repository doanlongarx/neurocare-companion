import type { FastifyInstance } from 'fastify';
import type { PoolClient } from 'pg';
import { z } from 'zod';
import { pool, withTransaction } from '../db/pool.js';
import {
  requirePatientDeviceAuth,
  requirePatientMembership,
} from '../middleware/auth.js';
import { writeAuditLog } from '../services/AuditService.js';
import { pushDispatcher } from '../services/PushDispatcher.js';

async function recomputeDoseAggregate(
  doseInstanceId: string,
  client: PoolClient,
): Promise<string> {
  const items = await client.query<{ status: string }>(
    `SELECT status FROM dose_item_statuses WHERE dose_instance_id = $1`,
    [doseInstanceId],
  );
  const statuses = items.rows.map((r) => r.status);
  let aggregate = 'PENDING';
  if (statuses.length > 0) {
    const allConfirmed = statuses.every(
      (s) =>
        s === 'CONFIRMED_BY_PATIENT' ||
        s === 'CONFIRMED_BY_CAREGIVER' ||
        s === 'SKIPPED_PER_DOCTOR',
    );
    const anyTakenLate = statuses.some((s) => s === 'TAKEN_LATE');
    const allResolved = statuses.every((s) => s !== 'PENDING');
    const anyConfirmed = statuses.some(
      (s) =>
        s === 'CONFIRMED_BY_PATIENT' ||
        s === 'CONFIRMED_BY_CAREGIVER' ||
        s === 'TAKEN_LATE',
    );
    const allMissed = statuses.every((s) => s === 'MISSED');

    if (allMissed) aggregate = 'MISSED';
    else if (allConfirmed) aggregate = 'CONFIRMED';
    else if (allResolved && anyTakenLate) aggregate = 'TAKEN_LATE';
    else if (anyConfirmed) aggregate = 'PARTIALLY_CONFIRMED';
    else aggregate = 'PENDING';
  }

  await client.query(
    `UPDATE dose_instances SET aggregate_status = $2, updated_at = NOW() WHERE id = $1`,
    [doseInstanceId, aggregate],
  );
  return aggregate;
}

const outboxEventSchema = z.discriminatedUnion('eventType', [
  z.object({
    clientEventId: z.string().min(8),
    eventType: z.literal('DOSE_ITEM_CONFIRM'),
    doseInstanceId: z.string().uuid(),
    medicationId: z.string().uuid(),
    confirmedAtUtc: z.string().datetime(),
    proofPhotoKey: z.string().nullable().optional(),
  }),
  z.object({
    clientEventId: z.string().min(8),
    eventType: z.literal('DOSE_ITEM_TAKEN_LATE'),
    doseInstanceId: z.string().uuid(),
    medicationId: z.string().uuid(),
    actualTakenAtUtc: z.string().datetime(),
  }),
  z.object({
    clientEventId: z.string().min(8),
    eventType: z.literal('SYMPTOM_LOG'),
    loggedAtUtc: z.string().datetime(),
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
  }),
  z.object({
    clientEventId: z.string().min(8),
    eventType: z.literal('PERMISSION_HEALTH_UPDATE'),
    permissionHealth: z.object({
      exactAlarmGranted: z.boolean(),
      fullScreenIntentGranted: z.boolean(),
      notificationsGranted: z.boolean(),
      batteryOptimizationIgnored: z.boolean(),
      osVersion: z.string().optional(),
      manufacturer: z.string().optional(),
    }),
  }),
  z.object({
    clientEventId: z.string().min(8),
    eventType: z.literal('CLOCK_ANOMALY_REPORT'),
    anomalyType: z.enum([
      'TIMEZONE_CHANGED',
      'MANUAL_CLOCK_SHIFT',
      'AUTO_TIME_DISABLED_AFTER_REBOOT',
    ]),
    previousTz: z.string(),
    detectedTz: z.string(),
    driftSeconds: z.number().int(),
    autoTimeEnabled: z.boolean(),
  }),
]);

const outboxBatchSchema = z.object({
  events: z.array(outboxEventSchema).min(1).max(100),
});

const caregiverOverrideSchema = z.object({
  newStatus: z.enum([
    'PENDING',
    'CONFIRMED_BY_CAREGIVER',
    'TAKEN_LATE',
    'MISSED',
    'SKIPPED_PER_DOCTOR',
  ]),
  reasonCode: z.enum([
    'PATIENT_ACCIDENTAL_TAP',
    'PILLBOX_STILL_FULL',
    'ACTUAL_TIME_CORRECTION',
    'DOCTOR_INSTRUCTED_SKIP',
    'CAREGIVER_ASSISTED',
    'OTHER',
  ]),
  reasonNote: z.string().min(2, 'Bắt buộc nhập lý do chỉnh sửa trạng thái liều.').max(500),
  actualTakenAtUtc: z.string().datetime().optional(),
});

const recordLateSchema = z.object({
  actualTakenAtUtc: z.string().datetime(),
  note: z.string().max(300).optional(),
});

export async function dosesAndSyncRoutes(app: FastifyInstance): Promise<void> {
  // Fetch doses with per-pill items for caregiver dashboard
  app.get(
    '/v1/patients/:patientId/doses',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const query = req.query as { hoursBack?: string; hoursAhead?: string };
      const hoursBack = Math.min(168, Math.max(1, Number(query.hoursBack ?? 24)));
      const hoursAhead = Math.min(168, Math.max(1, Number(query.hoursAhead ?? 24)));

      const res = await pool.query(
        `SELECT di.*,
                (
                  SELECT json_agg(
                    json_build_object(
                      'id', dis.id,
                      'medicationId', dis.medication_id,
                      'medicationName', m.name,
                      'dosageStrength', m.dosage_strength,
                      'pillPhotoKey', m.current_pill_photo_key,
                      'packPhotoKey', m.current_pack_photo_key,
                      'expectedQty', dis.expected_qty,
                      'status', dis.status,
                      'actualTakenAtUtc', dis.actual_taken_at_utc,
                      'confirmedAtUtc', dis.confirmed_at_utc,
                      'syncedAtUtc', dis.synced_at_utc,
                      'syncedLate', dis.synced_late,
                      'isLockedForPatient', dis.is_locked_for_patient,
                      'missedDoseDoctorInstruction', m.missed_dose_doctor_instruction,
                      'mealRuleType', m.meal_rule_type,
                      'mealOffsetMinutes', m.meal_offset_minutes
                    ) ORDER BY m.name ASC
                  )
                  FROM dose_item_statuses dis
                  JOIN medications m ON m.id = dis.medication_id
                  WHERE dis.dose_instance_id = di.id
                ) AS items
         FROM dose_instances di
         WHERE di.patient_id = $1
           AND di.scheduled_at_utc >= NOW() - ($2 || ' hours')::interval
           AND di.scheduled_at_utc <= NOW() + ($3 || ' hours')::interval
         ORDER BY di.scheduled_at_utc ASC`,
        [patientId, hoursBack, hoursAhead],
      );

      return { doses: res.rows };
    },
  );

  // Patient Device idempotent offline outbox sync (Scenarios 3, 4, 5, 8)
  app.post(
    '/v1/devices/sync/outbox',
    { preHandler: requirePatientDeviceAuth },
    async (req, reply) => {
      const parsed = outboxBatchSchema.safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({
          error: 'VALIDATION_ERROR',
          details: parsed.error.flatten(),
        });
      }
      const { deviceId, patientId } = req.patientDevice!;
      const results: Array<{
        clientEventId: string;
        status: string;
        conflictDetected?: boolean;
      }> = [];
      const postCommitPushes: Array<() => Promise<void>> = [];

      for (const ev of parsed.data.events) {
        const res = await withTransaction(async (client) => {
          const dup = await client.query<{ result_status: string }>(
            `SELECT result_status FROM processed_client_events WHERE client_event_id = $1`,
            [ev.clientEventId],
          );
          if (dup.rowCount && dup.rowCount > 0) {
            return {
              clientEventId: ev.clientEventId,
              status: 'ALREADY_PROCESSED',
            };
          }

          if (
            ev.eventType === 'DOSE_ITEM_CONFIRM' ||
            ev.eventType === 'DOSE_ITEM_TAKEN_LATE'
          ) {
            const itemRes = await client.query<{
              id: string;
              status: string;
              confirmed_at_utc: Date | null;
              slot_label: string;
              escalation_due_at_utc: Date;
            }>(
              `SELECT dis.id, dis.status, dis.confirmed_at_utc, di.slot_label, di.escalation_due_at_utc
               FROM dose_item_statuses dis
               JOIN dose_instances di ON di.id = dis.dose_instance_id
               WHERE dis.dose_instance_id = $1
                 AND dis.medication_id = $2
                 AND di.patient_id = $3
               FOR UPDATE OF dis`,
              [ev.doseInstanceId, ev.medicationId, patientId],
            );

            if (itemRes.rowCount === 0) {
              await client.query(
                `INSERT INTO processed_client_events (client_event_id, patient_device_id, event_type, result_status)
                 VALUES ($1, $2, $3, 'TARGET_NOT_FOUND')`,
                [ev.clientEventId, deviceId, ev.eventType],
              );
              return { clientEventId: ev.clientEventId, status: 'TARGET_NOT_FOUND' };
            }

            const item = itemRes.rows[0];
            const eventTimeIso =
              ev.eventType === 'DOSE_ITEM_CONFIRM'
                ? ev.confirmedAtUtc
                : ev.actualTakenAtUtc;
            const targetStatus =
              ev.eventType === 'DOSE_ITEM_CONFIRM'
                ? 'CONFIRMED_BY_PATIENT'
                : 'TAKEN_LATE';
            const syncedLate =
              Date.now() > item.escalation_due_at_utc.getTime() ||
              Date.now() - new Date(eventTimeIso).getTime() > 120_000;

            // SCENARIO 8 CONFLICT CHECK: Caregiver already manually recorded a status while patient was offline!
            if (
              item.status !== 'PENDING' &&
              item.status !== targetStatus
            ) {
              await client.query(
                `UPDATE dose_instances SET needs_conflict_review = TRUE, updated_at = NOW()
                 WHERE id = $1`,
                [ev.doseInstanceId],
              );

              await writeAuditLog(
                {
                  patientId,
                  entityType: 'DOSE_ITEM',
                  entityId: item.id,
                  action: 'OFFLINE_SYNC_CONFLICT_DETECTED',
                  actorRole: 'PATIENT_DEVICE',
                  actorDeviceId: deviceId,
                  oldValue: {
                    serverStatus: item.status,
                    serverConfirmedAt: item.confirmed_at_utc,
                  },
                  newValue: {
                    offlineDeviceEvent: ev.eventType,
                    offlineRecordedAt: eventTimeIso,
                    clientEventId: ev.clientEventId,
                  },
                  reasonCode: 'SYNC_CONFLICT',
                  reasonNote:
                    'Máy bệnh nhân đồng bộ muộn phát hiện khác biệt với trạng thái người chăm sóc đã ghi nhận trước đó. Không ghi đè tự động.',
                },
                client,
              );

              await client.query(
                `INSERT INTO processed_client_events (client_event_id, patient_device_id, event_type, result_status)
                 VALUES ($1, $2, $3, 'CONFLICT_FLAGGED')`,
                [ev.clientEventId, deviceId, ev.eventType],
              );

              postCommitPushes.push(() =>
                pushDispatcher.notifyCaregivers({
                  patientId,
                  eventType: 'OFFLINE_SYNC_CONFLICT',
                  title: 'Phát hiện chênh lệch đồng bộ — Cần kiểm tra hộp thuốc',
                  body: `Máy bệnh nhân vừa đồng bộ xác nhận khung giờ "${item.slot_label}" (lúc ${new Date(eventTimeIso).toLocaleTimeString('vi-VN', { timeZone: 'Asia/Ho_Chi_Minh', hour: '2-digit', minute: '2-digit' })}), khác với trạng thái đã ghi nhận trước đó trên hệ thống. Vui lòng kiểm tra lại hộp thuốc.`,
                  data: {
                    doseInstanceId: ev.doseInstanceId,
                    conflictDetected: 'true',
                  },
                }),
              );

              return {
                clientEventId: ev.clientEventId,
                status: 'CONFLICT_FLAGGED',
                conflictDetected: true,
              };
            }

            // Normal or late-arriving offline sync (no caregiver conflict)
            await client.query(
              `UPDATE dose_item_statuses
               SET status = $2,
                   actual_taken_at_utc = $3,
                   confirmed_at_utc = $3,
                   synced_at_utc = NOW(),
                   synced_late = $4,
                   is_locked_for_patient = TRUE,
                   proof_photo_key = COALESCE($5, proof_photo_key),
                   last_client_event_id = $6,
                   updated_at = NOW()
               WHERE id = $1`,
              [
                item.id,
                targetStatus,
                eventTimeIso,
                syncedLate,
                ev.eventType === 'DOSE_ITEM_CONFIRM' ? (ev.proofPhotoKey ?? null) : null,
                ev.clientEventId,
              ],
            );

            const agg = await recomputeDoseAggregate(ev.doseInstanceId, client);

            // Close any open Watchdog incident if all pills in slot are now accounted for
            let closedIncident = false;
            if (agg === 'CONFIRMED' || agg === 'TAKEN_LATE') {
              const closeRes = await client.query(
                `UPDATE escalation_incidents
                 SET status = 'RESOLVED',
                     resolved_at_utc = NOW(),
                     resolution_type = CASE WHEN $2 THEN 'PATIENT_OFFLINE_SYNC_RECEIVED' ELSE 'PATIENT_CONFIRMED' END,
                     updated_at = NOW()
                 WHERE dose_instance_id = $1 AND status IN ('OPEN', 'CLAIMED', 'REOPENED')
                 RETURNING id`,
                [ev.doseInstanceId, syncedLate],
              );
              closedIncident = (closeRes.rowCount ?? 0) > 0;
            }

            await writeAuditLog(
              {
                patientId,
                entityType: 'DOSE_ITEM',
                entityId: item.id,
                action:
                  ev.eventType === 'DOSE_ITEM_TAKEN_LATE'
                    ? 'PATIENT_RECORDED_LATE_DOSE_TIME'
                    : 'PATIENT_CONFIRMED_DOSE_ITEM',
                actorRole: 'PATIENT_DEVICE',
                actorDeviceId: deviceId,
                oldValue: { status: item.status },
                newValue: {
                  status: targetStatus,
                  actualTakenAtUtc: eventTimeIso,
                  syncedLate,
                  aggregateStatus: agg,
                },
              },
              client,
            );

            await client.query(
              `INSERT INTO processed_client_events (client_event_id, patient_device_id, event_type, result_status)
               VALUES ($1, $2, $3, 'APPLIED')`,
              [ev.clientEventId, deviceId, ev.eventType],
            );

            if (syncedLate || closedIncident) {
              postCommitPushes.push(() =>
                pushDispatcher.notifyCaregivers({
                  patientId,
                  eventType: 'OFFLINE_CONFIRMATION_SYNCED',
                  title: 'Đã nhận đồng bộ từ máy bệnh nhân',
                  body: `Máy bệnh nhân vừa đồng bộ xác nhận khung giờ "${item.slot_label}" (ghi nhận lúc ${new Date(eventTimeIso).toLocaleTimeString('vi-VN', { timeZone: 'Asia/Ho_Chi_Minh', hour: '2-digit', minute: '2-digit' })}).`,
                  data: {
                    doseInstanceId: ev.doseInstanceId,
                    aggregateStatus: agg,
                  },
                }),
              );
            }

            return { clientEventId: ev.clientEventId, status: 'APPLIED' };
          }

          if (ev.eventType === 'SYMPTOM_LOG') {
            await client.query(
              `INSERT INTO symptom_logs (
                 patient_id, logged_at_utc, category, state_code, note, logged_by_role, client_event_id
               ) VALUES ($1,$2,$3,$4,$5,'PATIENT',$6)
               ON CONFLICT (client_event_id) DO NOTHING`,
              [
                patientId,
                ev.loggedAtUtc,
                ev.category,
                ev.stateCode,
                ev.note ?? null,
                ev.clientEventId,
              ],
            );
            await client.query(
              `INSERT INTO processed_client_events (client_event_id, patient_device_id, event_type, result_status)
               VALUES ($1, $2, $3, 'APPLIED')`,
              [ev.clientEventId, deviceId, ev.eventType],
            );
            return { clientEventId: ev.clientEventId, status: 'APPLIED' };
          }

          if (ev.eventType === 'PERMISSION_HEALTH_UPDATE') {
            const h = ev.permissionHealth;
            await client.query(
              `UPDATE patient_devices
               SET permission_health_json = $2::jsonb,
                   os_version = COALESCE($3, os_version),
                   manufacturer = COALESCE($4, manufacturer),
                   updated_at = NOW()
               WHERE id = $1`,
              [
                deviceId,
                JSON.stringify(h),
                h.osVersion ?? null,
                h.manufacturer ?? null,
              ],
            );

            const missingList: string[] = [];
            if (!h.exactAlarmGranted) missingList.push('Báo thức chính xác (Exact Alarm)');
            if (!h.fullScreenIntentGranted) missingList.push('Hiển thị toàn màn hình (Full-Screen)');
            if (!h.notificationsGranted) missingList.push('Thông báo');
            if (!h.batteryOptimizationIgnored) missingList.push('Tắt tối ưu hóa pin');

            if (missingList.length > 0) {
              await writeAuditLog(
                {
                  patientId,
                  entityType: 'PATIENT_DEVICE_PERMISSIONS',
                  entityId: deviceId,
                  action: 'PERMISSION_DEGRADED',
                  actorRole: 'PATIENT_DEVICE',
                  actorDeviceId: deviceId,
                  newValue: h,
                },
                client,
              );
              postCommitPushes.push(() =>
                pushDispatcher.notifyCaregivers({
                  patientId,
                  eventType: 'PATIENT_PERMISSION_DEGRADED',
                  title: 'Cảnh báo quyền báo thức trên máy bệnh nhân bị tắt',
                  body: `Máy bệnh nhân đang thiếu quyền quan trọng: ${missingList.join(', ')}. Chuông nhắc có thể bị trễ hoặc không hiện toàn màn hình — vui lòng kiểm tra bật lại.`,
                  data: { deviceId },
                }),
              );
            }

            await client.query(
              `INSERT INTO processed_client_events (client_event_id, patient_device_id, event_type, result_status)
               VALUES ($1, $2, $3, 'APPLIED')`,
              [ev.clientEventId, deviceId, ev.eventType],
            );
            return { clientEventId: ev.clientEventId, status: 'APPLIED' };
          }

          // CLOCK_ANOMALY_REPORT (Scenario 5)
          const anomRes = await client.query<{ id: string }>(
            `INSERT INTO clock_anomaly_events (
               patient_id, patient_device_id, anomaly_type,
               previous_tz, detected_tz, drift_seconds, auto_time_enabled
             ) VALUES ($1,$2,$3,$4,$5,$6,$7)
             RETURNING id`,
            [
              patientId,
              deviceId,
              ev.anomalyType,
              ev.previousTz,
              ev.detectedTz,
              ev.driftSeconds,
              ev.autoTimeEnabled,
            ],
          );

          await client.query(
            `UPDATE patient_devices SET clock_status = 'REVIEW_REQUIRED', updated_at = NOW()
             WHERE id = $1`,
            [deviceId],
          );

          await writeAuditLog(
            {
              patientId,
              entityType: 'CLOCK_ANOMALY',
              entityId: anomRes.rows[0].id,
              action: 'CLOCK_OR_TIMEZONE_ANOMALY_DETECTED',
              actorRole: 'PATIENT_DEVICE',
              actorDeviceId: deviceId,
              newValue: ev,
            },
            client,
          );

          await client.query(
            `INSERT INTO processed_client_events (client_event_id, patient_device_id, event_type, result_status)
             VALUES ($1, $2, $3, 'APPLIED')`,
            [ev.clientEventId, deviceId, ev.eventType],
          );

          const driftMin = Math.round(ev.driftSeconds / 60);
          postCommitPushes.push(() =>
            pushDispatcher.notifyCaregivers({
              patientId,
              eventType: 'CLOCK_ANOMALY_DETECTED',
              title: 'Cảnh báo thay đổi đồng hồ / múi giờ máy bệnh nhân',
              body: `Phát hiện ${ev.anomalyType === 'TIMEZONE_CHANGED' ? `đổi múi giờ (${ev.previousTz} → ${ev.detectedTz})` : ev.anomalyType === 'AUTO_TIME_DISABLED_AFTER_REBOOT' ? 'tắt giờ tự động sau khởi động lại máy' : `chỉnh giờ thủ công (lệch ${driftMin} phút)`}. Hệ thống CHƯA tự dời lịch thuốc. Vui lòng mở ứng dụng để xác nhận giữ giờ cũ hay áp dụng giờ mới.`,
              data: {
                anomalyId: anomRes.rows[0].id,
                anomalyType: ev.anomalyType,
              },
            }),
          );

          return { clientEventId: ev.clientEventId, status: 'APPLIED' };
        });

        results.push(res);
      }

      for (const fn of postCommitPushes) {
        await fn();
      }

      await pool.query(
        `UPDATE patient_devices SET last_sync_at_utc = NOW(), last_seen_at_utc = NOW() WHERE id = $1`,
        [deviceId],
      );

      return {
        serverUtcMs: Date.now(),
        results,
      };
    },
  );

  // SCENARIO 2: Caregiver-only accidental tap override with mandatory reason + immutable Audit Log
  app.post(
    '/v1/patients/:patientId/doses/:doseInstanceId/items/:itemId/caregiver-override',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
    async (req, reply) => {
      const { patientId, doseInstanceId, itemId } = req.params as {
        patientId: string;
        doseInstanceId: string;
        itemId: string;
      };
      const parsed = caregiverOverrideSchema.safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({
          error: 'VALIDATION_ERROR',
          message: 'Cần cung cấp trạng thái mới và lý do chỉnh sửa cụ thể.',
          details: parsed.error.flatten(),
        });
      }
      const d = parsed.data;

      const updated = await withTransaction(async (client) => {
        const curRes = await client.query<{
          id: string;
          status: string;
          actual_taken_at_utc: Date | null;
          is_locked_for_patient: boolean;
          slot_label: string;
        }>(
          `SELECT dis.id, dis.status, dis.actual_taken_at_utc, dis.is_locked_for_patient, di.slot_label
           FROM dose_item_statuses dis
           JOIN dose_instances di ON di.id = dis.dose_instance_id
           WHERE dis.id = $1 AND dis.dose_instance_id = $2 AND di.patient_id = $3
           FOR UPDATE OF dis`,
          [itemId, doseInstanceId, patientId],
        );
        if (curRes.rowCount === 0) return null;
        const oldRow = curRes.rows[0];

        const nextLocked = d.newStatus !== 'PENDING';
        const takenAt =
          d.actualTakenAtUtc ??
          (d.newStatus === 'CONFIRMED_BY_CAREGIVER' || d.newStatus === 'TAKEN_LATE'
            ? new Date().toISOString()
            : null);

        const upd = await client.query(
          `UPDATE dose_item_statuses
           SET status = $2,
               actual_taken_at_utc = $3,
               confirmed_at_utc = CASE WHEN $2 IN ('CONFIRMED_BY_CAREGIVER','TAKEN_LATE') THEN NOW() ELSE NULL END,
               is_locked_for_patient = $4,
               updated_at = NOW()
           WHERE id = $1
           RETURNING *`,
          [itemId, d.newStatus, takenAt, nextLocked],
        );

        const agg = await recomputeDoseAggregate(doseInstanceId, client);

        // Clear conflict review flag once Primary Caregiver explicitly adjudicates
        await client.query(
          `UPDATE dose_instances SET needs_conflict_review = FALSE, updated_at = NOW()
           WHERE id = $1`,
          [doseInstanceId],
        );

        if (agg === 'CONFIRMED' || agg === 'TAKEN_LATE') {
          await client.query(
            `UPDATE escalation_incidents
             SET status = 'RESOLVED',
                 resolved_by_user_id = $2,
                 resolved_at_utc = NOW(),
                 resolution_type = 'CAREGIVER_OVERRIDE',
                 updated_at = NOW()
             WHERE dose_instance_id = $1 AND status IN ('OPEN', 'CLAIMED', 'REOPENED')`,
            [doseInstanceId, req.caregiver!.userId],
          );
        }

        await writeAuditLog(
          {
            patientId,
            entityType: 'DOSE_ITEM',
            entityId: itemId,
            action: 'CAREGIVER_OVERRIDE_DOSE_STATUS',
            actorUserId: req.caregiver!.userId,
            actorRole: 'PRIMARY_CAREGIVER',
            oldValue: {
              status: oldRow.status,
              actualTakenAtUtc: oldRow.actual_taken_at_utc,
              isLockedForPatient: oldRow.is_locked_for_patient,
            },
            newValue: {
              status: d.newStatus,
              actualTakenAtUtc: takenAt,
              isLockedForPatient: nextLocked,
            },
            reasonCode: d.reasonCode,
            reasonNote: d.reasonNote,
          },
          client,
        );

        return {
          item: upd.rows[0],
          aggregateStatus: agg,
          slotLabel: oldRow.slot_label,
          oldStatus: oldRow.status,
        };
      });

      if (!updated) {
        return reply.code(404).send({ error: 'DOSE_ITEM_NOT_FOUND' });
      }

      await pushDispatcher.notifyCaregivers({
        patientId,
        eventType: 'CAREGIVER_DOSE_OVERRIDDEN',
        title: 'Người chăm sóc chính đã chỉnh sửa trạng thái liều',
        body: `${req.caregiver!.fullName} đã sửa khung giờ "${updated.slotLabel}" (${updated.oldStatus} → ${d.newStatus}). Lý do: ${d.reasonNote}.`,
        excludeUserId: req.caregiver!.userId,
        data: { doseInstanceId, itemId },
      });

      return updated;
    },
  );

  // SCENARIO 3: Record actual late dose time by Caregiver — strictly NO clinical advice returned
  app.post(
    '/v1/patients/:patientId/doses/:doseInstanceId/items/:itemId/record-late',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req, reply) => {
      const { patientId, doseInstanceId, itemId } = req.params as {
        patientId: string;
        doseInstanceId: string;
        itemId: string;
      };
      if (
        req.membership!.role === 'FOLLOWER' &&
        !req.membership!.canConfirmOnBehalf
      ) {
        return reply.code(403).send({
          error: 'INSUFFICIENT_PERMISSION',
          message: 'Người chăm sóc chính chưa bật quyền ghi nhận hộ cho tài khoản này.',
        });
      }
      const parsed = recordLateSchema.safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({ error: 'VALIDATION_ERROR' });
      }

      const result = await withTransaction(async (client) => {
        const cur = await client.query<{
          id: string;
          status: string;
          scheduled_at_utc: Date;
        }>(
          `SELECT dis.id, dis.status, di.scheduled_at_utc
           FROM dose_item_statuses dis
           JOIN dose_instances di ON di.id = dis.dose_instance_id
           WHERE dis.id = $1 AND dis.dose_instance_id = $2 AND di.patient_id = $3
           FOR UPDATE OF dis`,
          [itemId, doseInstanceId, patientId],
        );
        if (cur.rowCount === 0) return null;

        const actualDate = new Date(parsed.data.actualTakenAtUtc);
        const delayMinutes = Math.round(
          (actualDate.getTime() - cur.rows[0].scheduled_at_utc.getTime()) / 60_000,
        );

        const upd = await client.query(
          `UPDATE dose_item_statuses
           SET status = 'TAKEN_LATE',
               actual_taken_at_utc = $2,
               confirmed_at_utc = NOW(),
               is_locked_for_patient = TRUE,
               updated_at = NOW()
           WHERE id = $1
           RETURNING *`,
          [itemId, parsed.data.actualTakenAtUtc],
        );

        const agg = await recomputeDoseAggregate(doseInstanceId, client);

        await writeAuditLog(
          {
            patientId,
            entityType: 'DOSE_ITEM',
            entityId: itemId,
            action: 'CAREGIVER_RECORDED_LATE_DOSE_TIME',
            actorUserId: req.caregiver!.userId,
            actorRole: req.membership!.role,
            oldValue: { status: cur.rows[0].status },
            newValue: {
              status: 'TAKEN_LATE',
              actualTakenAtUtc: parsed.data.actualTakenAtUtc,
              delayMinutes,
            },
            reasonCode: 'LATE_DOSE_LOGGED',
            reasonNote: parsed.data.note ?? 'Ghi nhận giờ uống trễ thực tế',
          },
          client,
        );

        return {
          item: upd.rows[0],
          aggregateStatus: agg,
          delayMinutes,
          // Mandatory safety notice — NEVER recommends taking/skipping/doubling
          safetyNotice:
            'Đã lưu giờ uống thực tế phục vụ theo dõi điều trị. Các liều tiếp theo giữ nguyên theo lịch gốc; ứng dụng không đưa ra khuyến cáo uống bù hay bỏ liều.',
        };
      });

      if (!result) {
        return reply.code(404).send({ error: 'DOSE_ITEM_NOT_FOUND' });
      }
      return result;
    },
  );
}
