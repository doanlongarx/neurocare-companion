import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { config } from '../config.js';
import { pool, withTransaction } from '../db/pool.js';
import {
  requirePatientDeviceAuth,
  requirePatientMembership,
} from '../middleware/auth.js';
import { writeAuditLog } from '../services/AuditService.js';
import { generateUpcomingDosesForPatient } from '../services/DoseGeneratorService.js';
import { pushDispatcher } from '../services/PushDispatcher.js';

const scheduleGroupInputSchema = z.object({
  id: z.string().uuid().optional(),
  label: z.string().min(1).max(80),
  localTimeHhmm: z.string().regex(/^([01][0-9]|2[0-3]):[0-5][0-9]$/),
  daysOfWeekMask: z.number().int().min(1).max(127).default(127),
  voiceRecordingKey: z.string().nullable().optional(),
  voiceSha256: z.string().nullable().optional(),
  escalationRepeatMinutes: z.number().int().min(3).max(60).default(10),
  items: z
    .array(
      z.object({
        medicationId: z.string().uuid(),
        pillQuantityDecimal: z.number().positive().max(20),
        displayOrder: z.number().int().min(0).default(0),
      }),
    )
    .min(1),
});

const putScheduleSchema = z.object({
  expectedScheduleVersion: z.number().int().min(1),
  groups: z.array(scheduleGroupInputSchema),
});

const scheduleAckSchema = z.object({
  appliedVersion: z.number().int().min(1),
  alarmCount: z.number().int().min(0),
  timezoneId: z.string().min(1),
  permissionHealth: z.record(z.unknown()).optional(),
});

export async function scheduleRoutes(app: FastifyInstance): Promise<void> {
  // Get full schedule + current two-phase sync deployment status (Scenario 9)
  app.get(
    '/v1/patients/:patientId/schedule',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const patientRes = await pool.query(
        `SELECT id, schedule_version, last_schedule_editor_name, canonical_timezone_id,
                escalation_grace_minutes, late_threshold_minutes, confirmation_policy,
                accessibility_config_json
         FROM patient_profiles
         WHERE id = $1 AND deleted_at IS NULL`,
        [patientId],
      );

      const groupsRes = await pool.query(
        `SELECT * FROM schedule_groups
         WHERE patient_id = $1 AND is_active = TRUE
         ORDER BY local_time_hhmm ASC`,
        [patientId],
      );

      const itemsRes = await pool.query(
        `SELECT sgi.*, m.name AS medication_name, m.dosage_strength, m.form_type,
                m.current_pill_photo_key, m.current_pill_photo_sha256,
                m.current_pack_photo_key, m.active_appearance_version,
                m.appearance_changed_at, m.manufacturer_batch_note,
                m.meal_rule_type, m.meal_offset_minutes,
                m.missed_dose_doctor_instruction, m.instruction_updated_at
         FROM schedule_group_items sgi
         JOIN schedule_groups sg ON sg.id = sgi.schedule_group_id AND sg.patient_id = $1 AND sg.is_active = TRUE
         JOIN medications m ON m.id = sgi.medication_id AND m.is_archived = FALSE
         ORDER BY sgi.display_order ASC`,
        [patientId],
      );

      const itemsByGroup = new Map<string, unknown[]>();
      for (const row of itemsRes.rows) {
        const list = itemsByGroup.get(row.schedule_group_id) ?? [];
        list.push(row);
        itemsByGroup.set(row.schedule_group_id, list);
      }

      const deviceRes = await pool.query(
        `SELECT id, device_name, applied_schedule_version, last_seen_at_utc,
                last_sync_at_utc, permission_health_json, clock_status
         FROM patient_devices
         WHERE patient_id = $1 AND is_active = TRUE
         ORDER BY last_seen_at_utc DESC
         LIMIT 1`,
        [patientId],
      );

      const deployRes = await pool.query(
        `SELECT * FROM schedule_sync_deployments
         WHERE patient_id = $1
         ORDER BY created_at_utc DESC
         LIMIT 1`,
        [patientId],
      );

      const serverVersion = patientRes.rows[0]?.schedule_version ?? 1;
      const activeDevice = deviceRes.rows[0] ?? null;
      const latestDeployment = deployRes.rows[0] ?? null;

      let syncBannerState: 'NO_DEVICE_PAIRED' | 'APPLIED' | 'PENDING_APPLY' | 'APPLY_OVERDUE' =
        'NO_DEVICE_PAIRED';
      if (activeDevice) {
        if (activeDevice.applied_schedule_version >= serverVersion) {
          syncBannerState = 'APPLIED';
        } else if (latestDeployment?.status === 'APPLY_OVERDUE') {
          syncBannerState = 'APPLY_OVERDUE';
        } else {
          syncBannerState = 'PENDING_APPLY';
        }
      }

      return {
        patient: patientRes.rows[0],
        groups: groupsRes.rows.map((g) => ({
          ...g,
          items: itemsByGroup.get(g.id) ?? [],
        })),
        syncStatus: {
          syncBannerState,
          serverScheduleVersion: serverVersion,
          deviceAppliedVersion: activeDevice?.applied_schedule_version ?? 0,
          deviceLastSeenAtUtc: activeDevice?.last_seen_at_utc ?? null,
          latestDeployment,
        },
      };
    },
  );

  // Replace/update grouped schedule atomically (ONLINE-ONLY, Optimistic Locking + Two-Phase Sync Deployment)
  app.put(
    '/v1/patients/:patientId/schedule',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
    async (req, reply) => {
      const { patientId } = req.params as { patientId: string };
      const parsed = putScheduleSchema.safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({
          error: 'VALIDATION_ERROR',
          details: parsed.error.flatten(),
        });
      }
      const { expectedScheduleVersion, groups } = parsed.data;

      const result = await withTransaction(async (client) => {
        // Optimistic Concurrency Control (Scenario 1 multi-caregiver edit conflict guard)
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
          [patientId, expectedScheduleVersion, req.caregiver!.fullName],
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
            lastEditorName: cur.rows[0]?.last_schedule_editor_name ?? null,
          };
        }

        const newVersion = verRes.rows[0].schedule_version;

        // Deactivate previous groups and insert updated groups cleanly
        await client.query(
          `UPDATE schedule_groups SET is_active = FALSE, updated_at = NOW()
           WHERE patient_id = $1`,
          [patientId],
        );

        const createdGroupIds: string[] = [];
        for (const g of groups) {
          const gRes = await client.query<{ id: string }>(
            `INSERT INTO schedule_groups (
               patient_id, label, local_time_hhmm, days_of_week_mask,
               voice_recording_key, voice_sha256, escalation_repeat_minutes, is_active
             ) VALUES ($1,$2,$3,$4,$5,$6,$7,TRUE)
             RETURNING id`,
            [
              patientId,
              g.label.trim(),
              g.localTimeHhmm,
              g.daysOfWeekMask,
              g.voiceRecordingKey ?? null,
              g.voiceSha256 ?? null,
              g.escalationRepeatMinutes,
            ],
          );
          const groupId = gRes.rows[0].id;
          createdGroupIds.push(groupId);

          for (const item of g.items) {
            await client.query(
              `INSERT INTO schedule_group_items (
                 schedule_group_id, medication_id, pill_quantity_decimal, display_order
               ) VALUES ($1,$2,$3,$4)`,
              [
                groupId,
                item.medicationId,
                item.pillQuantityDecimal,
                item.displayOrder,
              ],
            );
          }
        }

        // Remove unconfirmed future dose instances from deactivated groups so Watchdog doesn't fire stale alerts
        await client.query(
          `DELETE FROM dose_instances
           WHERE patient_id = $1
             AND aggregate_status = 'PENDING'
             AND scheduled_at_utc > NOW()
             AND schedule_group_id NOT IN (
               SELECT id FROM schedule_groups WHERE patient_id = $1 AND is_active = TRUE
             )`,
          [patientId],
        );

        await generateUpcomingDosesForPatient(patientId, 2, client);

        // Supersede any old pending sync deployments and create a new PENDING_APPLY deployment (Scenario 9)
        await client.query(
          `UPDATE schedule_sync_deployments
           SET status = 'SUPERSEDED'
           WHERE patient_id = $1 AND status IN ('PENDING_APPLY', 'APPLY_OVERDUE')`,
          [patientId],
        );

        const devRes = await client.query<{
          id: string;
          applied_schedule_version: number;
        }>(
          `SELECT id, applied_schedule_version
           FROM patient_devices
           WHERE patient_id = $1 AND is_active = TRUE
           ORDER BY last_seen_at_utc DESC
           LIMIT 1`,
          [patientId],
        );
        const activeDevice = devRes.rows[0] ?? null;
        const ackDeadline = new Date(
          Date.now() + config.scheduleAckDeadlineMinutes * 60_000,
        );

        const deployRes = await client.query(
          `INSERT INTO schedule_sync_deployments (
             patient_id, patient_device_id, target_version, status,
             created_by, ack_deadline_at_utc
           ) VALUES ($1,$2,$3,'PENDING_APPLY',$4,$5)
           RETURNING *`,
          [
            patientId,
            activeDevice?.id ?? null,
            newVersion,
            req.caregiver!.userId,
            ackDeadline,
          ],
        );

        await writeAuditLog(
          {
            patientId,
            entityType: 'SCHEDULE',
            entityId: patientId,
            action: 'SCHEDULE_UPDATED_PENDING_APPLY',
            actorUserId: req.caregiver!.userId,
            actorRole: 'PRIMARY_CAREGIVER',
            oldValue: { scheduleVersion: expectedScheduleVersion },
            newValue: {
              scheduleVersion: newVersion,
              groupCount: groups.length,
              deploymentId: deployRes.rows[0].id,
            },
          },
          client,
        );

        return {
          conflict: false as const,
          newScheduleVersion: newVersion,
          deviceAppliedVersion: activeDevice?.applied_schedule_version ?? 0,
          activeDeviceId: activeDevice?.id ?? null,
          deployment: deployRes.rows[0],
          createdGroupIds,
        };
      });

      if (result.conflict) {
        return reply.code(409).send({
          error: 'SCHEDULE_CONFLICT',
          message: `Lịch thuốc vừa được ${result.lastEditorName ?? 'người chăm sóc khác'} chỉnh sửa (v${result.currentVersion}). Vui lòng tải lại trước khi lưu để tránh ghi đè.`,
          currentScheduleVersion: result.currentVersion,
          lastEditorName: result.lastEditorName,
        });
      }

      // Send high-priority Data Push to wake Patient Device (Scenario 9)
      if (result.activeDeviceId) {
        await pushDispatcher.sendDataPushToPatientDevice({
          patientId,
          patientDeviceId: result.activeDeviceId,
          eventType: 'SYNC_SCHEDULE',
          data: {
            targetVersion: String(result.newScheduleVersion),
            deploymentId: result.deployment.id,
          },
        });
      }

      return {
        status: 'PENDING_APPLY',
        message: `Đã lưu lịch v${result.newScheduleVersion} trên máy chủ — Chưa áp dụng trên máy bệnh nhân (hiện đang chạy v${result.deviceAppliedVersion}).`,
        serverScheduleVersion: result.newScheduleVersion,
        deviceAppliedVersion: result.deviceAppliedVersion,
        deployment: result.deployment,
      };
    },
  );

  // Patient Device pulls authoritative schedule snapshot (called on FCM push, reconnect, and onResume)
  app.get(
    '/v1/devices/schedule-snapshot',
    { preHandler: requirePatientDeviceAuth },
    async (req) => {
      const { patientId, deviceId, appliedScheduleVersion } = req.patientDevice!;

      await generateUpcomingDosesForPatient(patientId, 2);

      const patientRes = await pool.query(
        `SELECT id, display_name, clinical_profile, country_code, locale_code,
                canonical_timezone_id, schedule_version, confirmation_policy,
                escalation_grace_minutes, late_threshold_minutes,
                accessibility_config_json, emergency_contacts_json
         FROM patient_profiles
         WHERE id = $1 AND deleted_at IS NULL`,
        [patientId],
      );

      const groupsRes = await pool.query(
        `SELECT * FROM schedule_groups
         WHERE patient_id = $1 AND is_active = TRUE
         ORDER BY local_time_hhmm ASC`,
        [patientId],
      );

      const itemsRes = await pool.query(
        `SELECT sgi.*, m.name AS medication_name, m.dosage_strength, m.form_type,
                m.current_pill_photo_key, m.current_pill_photo_sha256,
                m.current_pack_photo_key, m.active_appearance_version,
                m.appearance_changed_at, m.manufacturer_batch_note,
                m.meal_rule_type, m.meal_offset_minutes,
                m.missed_dose_doctor_instruction, m.instruction_updated_at
         FROM schedule_group_items sgi
         JOIN schedule_groups sg ON sg.id = sgi.schedule_group_id AND sg.patient_id = $1 AND sg.is_active = TRUE
         JOIN medications m ON m.id = sgi.medication_id AND m.is_archived = FALSE
         ORDER BY sgi.display_order ASC`,
        [patientId],
      );

      const upcomingDosesRes = await pool.query(
        `SELECT di.*,
                (
                  SELECT json_agg(dis ORDER BY dis.id)
                  FROM dose_item_statuses dis
                  WHERE dis.dose_instance_id = di.id
                ) AS items
         FROM dose_instances di
         WHERE di.patient_id = $1
           AND di.scheduled_at_utc >= NOW() - INTERVAL '6 hours'
           AND di.scheduled_at_utc <= NOW() + INTERVAL '14 days'
         ORDER BY di.scheduled_at_utc ASC`,
        [patientId],
      );

      const itemsByGroup = new Map<string, unknown[]>();
      for (const row of itemsRes.rows) {
        const list = itemsByGroup.get(row.schedule_group_id) ?? [];
        list.push(row);
        itemsByGroup.set(row.schedule_group_id, list);
      }

      await pool.query(
        `UPDATE patient_devices SET last_sync_at_utc = NOW() WHERE id = $1`,
        [deviceId],
      );

      return {
        serverUtcMs: Date.now(),
        patient: patientRes.rows[0],
        deviceAppliedVersion: appliedScheduleVersion,
        needsApply:
          (patientRes.rows[0]?.schedule_version ?? 1) > appliedScheduleVersion,
        groups: groupsRes.rows.map((g) => ({
          ...g,
          items: itemsByGroup.get(g.id) ?? [],
        })),
        upcomingDoses: upcomingDosesRes.rows,
      };
    },
  );

  // Patient Device ACKs ONLY AFTER SQLite transaction + Direct Boot index + media cache + Native Alarm reschedule
  app.post(
    '/v1/devices/schedule-ack',
    { preHandler: requirePatientDeviceAuth },
    async (req, reply) => {
      const parsed = scheduleAckSchema.safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({ error: 'VALIDATION_ERROR' });
      }
      const { deviceId, patientId } = req.patientDevice!;
      const { appliedVersion, alarmCount, timezoneId, permissionHealth } =
        parsed.data;

      await withTransaction(async (client) => {
        await client.query(
          `UPDATE patient_devices
           SET applied_schedule_version = GREATEST(applied_schedule_version, $2),
               last_sync_at_utc = NOW(),
               last_seen_at_utc = NOW(),
               permission_health_json = COALESCE($3::jsonb, permission_health_json),
               updated_at = NOW()
           WHERE id = $1`,
          [
            deviceId,
            appliedVersion,
            permissionHealth ? JSON.stringify(permissionHealth) : null,
          ],
        );

        await client.query(
          `UPDATE schedule_sync_deployments
           SET status = 'APPLIED',
               acked_at_utc = NOW(),
               reported_alarm_count = $3
           WHERE patient_id = $1
             AND target_version <= $2
             AND status IN ('PENDING_APPLY', 'APPLY_OVERDUE')`,
          [patientId, appliedVersion, alarmCount],
        );

        await writeAuditLog(
          {
            patientId,
            entityType: 'SCHEDULE_SYNC',
            entityId: deviceId,
            action: 'PATIENT_DEVICE_SCHEDULE_APPLIED',
            actorRole: 'PATIENT_DEVICE',
            actorDeviceId: deviceId,
            newValue: { appliedVersion, alarmCount, timezoneId },
          },
          client,
        );
      });

      await pushDispatcher.notifyCaregivers({
        patientId,
        eventType: 'SCHEDULE_APPLIED',
        title: 'Máy bệnh nhân đã áp dụng lịch mới',
        body: `Máy bệnh nhân đã xác nhận đặt lại ${alarmCount} báo thức cho lịch phiên bản v${appliedVersion}.`,
        data: {
          appliedVersion: String(appliedVersion),
          alarmCount: String(alarmCount),
        },
      });

      return {
        ok: true,
        appliedVersion,
        serverUtcMs: Date.now(),
      };
    },
  );
}
