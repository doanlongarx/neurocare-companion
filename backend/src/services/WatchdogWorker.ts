import { config } from '../config.js';
import { pool, withTransaction } from '../db/pool.js';
import { writeAuditLog } from './AuditService.js';
import { pushDispatcher } from './PushDispatcher.js';

function formatLastSeenVn(lastSeen: Date | null): string {
  if (!lastSeen) return 'chưa ghi nhận lần kết nối nào';
  const diffMin = Math.max(0, Math.round((Date.now() - lastSeen.getTime()) / 60_000));
  const hhmm = new Intl.DateTimeFormat('vi-VN', {
    timeZone: 'Asia/Ho_Chi_Minh',
    hour: '2-digit',
    minute: '2-digit',
    day: '2-digit',
    month: '2-digit',
    hour12: false,
  }).format(lastSeen);
  if (diffMin < 1) return `${hhmm} (vừa xong)`;
  if (diffMin < 60) return `${hhmm} (${diffMin} phút trước)`;
  const hrs = Math.floor(diffMin / 60);
  return `${hhmm} (${hrs} giờ trước — máy có thể đang ngoại tuyến)`;
}

export interface WatchdogTickSummary {
  escalatedDoses: number;
  reopenedIncidents: number;
  overdueScheduleDeployments: number;
}

/**
 * Schedule-driven Server-Side Watchdog (Scenario 6, 8, 9, 1):
 * - NEVER assumes background heartbeat from patient devices.
 * - Uses PostgreSQL `FOR UPDATE SKIP LOCKED` for idempotent concurrency-safe polling.
 * - ALWAYS uses non-accusatory wording "Chưa nhận được xác nhận" + last_seen_at_utc + double-dose warning.
 */
export async function runWatchdogTick(): Promise<WatchdogTickSummary> {
  const summary: WatchdogTickSummary = {
    escalatedDoses: 0,
    reopenedIncidents: 0,
    overdueScheduleDeployments: 0,
  };

  // 1. Escalate overdue unconfirmed doses (Scenarios 6 & 8)
  const escalatedPayloads: Array<{
    patientId: string;
    incidentId: string;
    doseInstanceId: string;
    slotLabel: string;
    alertMessage: string;
    smsEnabled: boolean;
  }> = [];

  await withTransaction(async (client) => {
    const overdueRes = await client.query<{
      dose_id: string;
      patient_id: string;
      slot_label: string;
      scheduled_at_utc: Date;
      aggregate_status: string;
      sms_escalation_enabled: boolean;
      last_seen_at_utc: Date | null;
      pending_items_count: string;
      total_items_count: string;
    }>(
      `SELECT
         di.id AS dose_id,
         di.patient_id,
         di.slot_label,
         di.scheduled_at_utc,
         di.aggregate_status,
         pp.sms_escalation_enabled,
         (
           SELECT MAX(pd.last_seen_at_utc)
           FROM patient_devices pd
           WHERE pd.patient_id = di.patient_id AND pd.is_active = TRUE
         ) AS last_seen_at_utc,
         (
           SELECT COUNT(*) FROM dose_item_statuses dis
           WHERE dis.dose_instance_id = di.id AND dis.status = 'PENDING'
         ) AS pending_items_count,
         (
           SELECT COUNT(*) FROM dose_item_statuses dis
           WHERE dis.dose_instance_id = di.id
         ) AS total_items_count
       FROM dose_instances di
       JOIN patient_profiles pp ON pp.id = di.patient_id AND pp.deleted_at IS NULL
       WHERE di.aggregate_status IN ('PENDING', 'PARTIALLY_CONFIRMED')
         AND di.escalation_due_at_utc <= NOW()
         AND di.watchdog_stage = 0
       ORDER BY di.escalation_due_at_utc ASC
       LIMIT 50
       FOR UPDATE OF di SKIP LOCKED`,
    );

    for (const row of overdueRes.rows) {
      const pendingCount = Number(row.pending_items_count);
      const totalCount = Number(row.total_items_count);
      const confirmedCount = Math.max(0, totalCount - pendingCount);
      const lastSeenText = formatLastSeenVn(row.last_seen_at_utc);

      const partialPrefix =
        confirmedCount > 0
          ? `Đã xác nhận ${confirmedCount}/${totalCount} thuốc. `
          : '';

      // STRICT SAFETY WORDING (Scenario 8): NEVER say "Chưa uống" or "Bỏ liều"
      const alertMessage =
        `${partialPrefix}Chưa nhận được xác nhận từ máy bệnh nhân cho khung giờ "${row.slot_label}". ` +
        `Kết nối gần nhất của máy bệnh nhân: ${lastSeenText}. ` +
        `Vui lòng kiểm tra hộp thuốc hoặc hỏi trực tiếp người bệnh trước khi cho uống để tránh uống trùng.`;

      const incRes = await client.query<{ id: string }>(
        `INSERT INTO escalation_incidents (
           patient_id, dose_instance_id, status, alert_message, last_seen_at_snapshot
         ) VALUES ($1, $2, 'OPEN', $3, $4)
         ON CONFLICT (dose_instance_id) WHERE status IN ('OPEN', 'CLAIMED', 'REOPENED')
         DO UPDATE SET alert_message = EXCLUDED.alert_message, updated_at = NOW()
         RETURNING id`,
        [row.patient_id, row.dose_id, alertMessage, row.last_seen_at_utc],
      );

      await client.query(
        `UPDATE dose_instances SET watchdog_stage = 1, updated_at = NOW() WHERE id = $1`,
        [row.dose_id],
      );

      await writeAuditLog(
        {
          patientId: row.patient_id,
          entityType: 'ESCALATION_INCIDENT',
          entityId: incRes.rows[0].id,
          action: 'WATCHDOG_ESCALATED_UNCONFIRMED',
          actorRole: 'SYSTEM_WATCHDOG',
          newValue: {
            doseInstanceId: row.dose_id,
            pendingCount,
            totalCount,
            lastSeenAtUtc: row.last_seen_at_utc,
          },
        },
        client,
      );

      escalatedPayloads.push({
        patientId: row.patient_id,
        incidentId: incRes.rows[0].id,
        doseInstanceId: row.dose_id,
        slotLabel: row.slot_label,
        alertMessage,
        smsEnabled: row.sms_escalation_enabled,
      });
      summary.escalatedDoses++;
    }
  });

  for (const item of escalatedPayloads) {
    // PHI-free push notification: no drug names or diagnoses
    await pushDispatcher.notifyCaregivers({
      patientId: item.patientId,
      eventType: 'WATCHDOG_UNCONFIRMED_DOSE',
      title: 'Cần kiểm tra — Chưa nhận được xác nhận',
      body: item.alertMessage,
      data: {
        incidentId: item.incidentId,
        doseInstanceId: item.doseInstanceId,
      },
    });

    if (item.smsEnabled) {
      const caregivers = await pool.query<{ user_id: string }>(
        `SELECT user_id FROM caregiver_memberships
         WHERE patient_id = $1 AND status = 'ACTIVE' AND role = 'PRIMARY_CAREGIVER'`,
        [item.patientId],
      );
      for (const cg of caregivers.rows) {
        await pushDispatcher.sendSmsEscalationStub(
          item.patientId,
          cg.user_id,
          'WATCHDOG_UNCONFIRMED_DOSE',
          item.alertMessage,
        );
      }
    }
  }

  // 2. Reopen expired CLAIMED incidents (Scenario 1 anti-drop safeguard)
  const reopenedPayloads: Array<{
    patientId: string;
    incidentId: string;
    previousClaimer: string;
  }> = [];

  await withTransaction(async (client) => {
    const expiredClaims = await client.query<{
      id: string;
      patient_id: string;
      claimed_by_name: string | null;
    }>(
      `SELECT id, patient_id, claimed_by_name
       FROM escalation_incidents
       WHERE status = 'CLAIMED'
         AND claim_expires_at_utc IS NOT NULL
         AND claim_expires_at_utc <= NOW()
       LIMIT 50
       FOR UPDATE SKIP LOCKED`,
    );

    for (const row of expiredClaims.rows) {
      await client.query(
        `UPDATE escalation_incidents
         SET status = 'REOPENED',
             claimed_by_user_id = NULL,
             claimed_by_name = NULL,
             claimed_at_utc = NULL,
             claim_expires_at_utc = NULL,
             updated_at = NOW()
         WHERE id = $1`,
        [row.id],
      );
      reopenedPayloads.push({
        patientId: row.patient_id,
        incidentId: row.id,
        previousClaimer: row.claimed_by_name ?? 'Người chăm sóc',
      });
      summary.reopenedIncidents++;
    }
  });

  for (const item of reopenedPayloads) {
    await pushDispatcher.notifyCaregivers({
      patientId: item.patientId,
      eventType: 'INCIDENT_CLAIM_EXPIRED',
      title: 'Cảnh báo cần tiếp nhận lại',
      body: `Đã quá ${config.incidentClaimTtlMinutes} phút kể từ khi ${item.previousClaimer} nhận kiểm tra nhưng chưa hoàn tất. Vui lòng kiểm tra lại.`,
      data: { incidentId: item.incidentId },
    });
  }

  // 3. Alert caregivers when remote schedule edit stays PENDING_APPLY past deadline (Scenario 9)
  const overdueDeploys: Array<{
    patientId: string;
    deploymentId: string;
    targetVersion: number;
    appliedVersion: number;
    lastSeen: Date | null;
  }> = [];

  await withTransaction(async (client) => {
    const staleRes = await client.query<{
      id: string;
      patient_id: string;
      target_version: number;
      applied_schedule_version: number | null;
      last_seen_at_utc: Date | null;
    }>(
      `SELECT
         d.id,
         d.patient_id,
         d.target_version,
         pd.applied_schedule_version,
         pd.last_seen_at_utc
       FROM schedule_sync_deployments d
       LEFT JOIN patient_devices pd ON pd.id = d.patient_device_id
       WHERE d.status = 'PENDING_APPLY'
         AND d.ack_deadline_at_utc <= NOW()
         AND d.overdue_alert_sent_at IS NULL
       LIMIT 50
       FOR UPDATE OF d SKIP LOCKED`,
    );

    for (const row of staleRes.rows) {
      await client.query(
        `UPDATE schedule_sync_deployments
         SET status = 'APPLY_OVERDUE', overdue_alert_sent_at = NOW()
         WHERE id = $1`,
        [row.id],
      );
      overdueDeploys.push({
        patientId: row.patient_id,
        deploymentId: row.id,
        targetVersion: row.target_version,
        appliedVersion: row.applied_schedule_version ?? 0,
        lastSeen: row.last_seen_at_utc,
      });
      summary.overdueScheduleDeployments++;
    }
  });

  for (const dep of overdueDeploys) {
    const lastSeenText = formatLastSeenVn(dep.lastSeen);
    await pushDispatcher.notifyCaregivers({
      patientId: dep.patientId,
      eventType: 'SCHEDULE_APPLY_OVERDUE',
      title: 'Thay đổi lịch thuốc CHƯA được áp dụng',
      body: `Lịch mới (v${dep.targetVersion}) chưa được máy bệnh nhân xác nhận áp dụng. Máy bệnh nhân hiện VẪN ĐANG CHẠY LỊCH CŨ (v${dep.appliedVersion}). Kết nối gần nhất: ${lastSeenText}.`,
      data: {
        deploymentId: dep.deploymentId,
        targetVersion: String(dep.targetVersion),
        appliedVersion: String(dep.appliedVersion),
      },
    });
  }

  return summary;
}

let timer: NodeJS.Timeout | null = null;

export function startWatchdogWorker(): void {
  if (timer) return;
  timer = setInterval(() => {
    runWatchdogTick().catch((err) => {
      console.error('[WatchdogWorker] tick error:', err);
    });
  }, config.watchdogIntervalMs);
  console.log(
    `[WatchdogWorker] Started (interval=${config.watchdogIntervalMs}ms, SKIP LOCKED mode).`,
  );
}

export function stopWatchdogWorker(): void {
  if (timer) {
    clearInterval(timer);
    timer = null;
  }
}
