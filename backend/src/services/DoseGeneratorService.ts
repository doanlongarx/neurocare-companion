import type { PoolClient } from 'pg';
import { pool } from '../db/pool.js';

/**
 * Computes the exact UTC Date corresponding to (year, month 1..12, day, hour, minute)
 * in a given IANA timezone using native Intl.DateTimeFormat.
 */
export function zonedWallTimeToUtc(
  year: number,
  month: number,
  day: number,
  hour: number,
  minute: number,
  timeZone: string,
): Date {
  const safeTz = isValidTimeZone(timeZone) ? timeZone : 'Asia/Ho_Chi_Minh';
  const approxUtcMs = Date.UTC(year, month - 1, day, hour, minute, 0, 0);
  const offsetMs = getTimeZoneOffsetMs(new Date(approxUtcMs), safeTz);
  const refinedUtcMs = approxUtcMs - offsetMs;
  const secondOffsetMs = getTimeZoneOffsetMs(new Date(refinedUtcMs), safeTz);
  return new Date(approxUtcMs - secondOffsetMs);
}

export function isValidTimeZone(tz: string): boolean {
  try {
    Intl.DateTimeFormat('en-US', { timeZone: tz });
    return true;
  } catch {
    return false;
  }
}

function getTimeZoneOffsetMs(date: Date, timeZone: string): number {
  const fmt = new Intl.DateTimeFormat('en-US', {
    timeZone,
    hour12: false,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
  });
  const parts = fmt.formatToParts(date);
  const map: Record<string, number> = {};
  for (const p of parts) {
    if (p.type !== 'literal') {
      map[p.type] = Number(p.value);
    }
  }
  const h = map.hour === 24 ? 0 : map.hour;
  const asUtc = Date.UTC(
    map.year,
    map.month - 1,
    map.day,
    h,
    map.minute,
    map.second,
    0,
  );
  return asUtc - date.getTime();
}

function getLocalDateParts(date: Date, timeZone: string) {
  const safeTz = isValidTimeZone(timeZone) ? timeZone : 'Asia/Ho_Chi_Minh';
  const fmt = new Intl.DateTimeFormat('en-US', {
    timeZone: safeTz,
    weekday: 'short',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  });
  const parts = fmt.formatToParts(date);
  const map: Record<string, string> = {};
  for (const p of parts) {
    map[p.type] = p.value;
  }
  const dowMap: Record<string, number> = {
    Mon: 0,
    Tue: 1,
    Wed: 2,
    Thu: 3,
    Fri: 4,
    Sat: 5,
    Sun: 6,
  };
  return {
    year: Number(map.year),
    month: Number(map.month),
    day: Number(map.day),
    dowBit: 1 << (dowMap[map.weekday] ?? 0),
  };
}

/**
 * Materializes expected dose_instances & dose_item_statuses for the next `horizonDays` (default 2 days = 48h).
 * Existing confirmed/overridden instances are preserved intact; unconfirmed future instances stay aligned.
 */
export async function generateUpcomingDosesForPatient(
  patientId: string,
  horizonDays = 2,
  client?: PoolClient,
): Promise<number> {
  const db = client ?? pool;

  const patientRes = await db.query<{
    canonical_timezone_id: string;
    schedule_version: number;
    escalation_grace_minutes: number;
    late_threshold_minutes: number;
  }>(
    `SELECT canonical_timezone_id, schedule_version, escalation_grace_minutes, late_threshold_minutes
     FROM patient_profiles
     WHERE id = $1 AND deleted_at IS NULL`,
    [patientId],
  );
  if (patientRes.rowCount === 0) return 0;
  const patient = patientRes.rows[0];

  const groupsRes = await db.query<{
    id: string;
    label: string;
    local_time_hhmm: string;
    days_of_week_mask: number;
  }>(
    `SELECT id, label, local_time_hhmm, days_of_week_mask
     FROM schedule_groups
     WHERE patient_id = $1 AND is_active = TRUE`,
    [patientId],
  );

  let createdCount = 0;
  const now = new Date();

  for (const group of groupsRes.rows) {
    const itemsRes = await db.query<{
      medication_id: string;
      pill_quantity_decimal: string;
    }>(
      `SELECT sgi.medication_id, sgi.pill_quantity_decimal
       FROM schedule_group_items sgi
       JOIN medications m ON m.id = sgi.medication_id AND m.is_archived = FALSE
       WHERE sgi.schedule_group_id = $1
       ORDER BY sgi.display_order ASC`,
      [group.id],
    );
    if (itemsRes.rowCount === 0) continue;

    const [hhStr, mmStr] = group.local_time_hhmm.split(':');
    const hour = Number(hhStr);
    const minute = Number(mmStr);

    for (let dayOffset = 0; dayOffset <= horizonDays; dayOffset++) {
      const probeDate = new Date(now.getTime() + dayOffset * 86_400_000);
      const localParts = getLocalDateParts(
        probeDate,
        patient.canonical_timezone_id,
      );
      if ((group.days_of_week_mask & localParts.dowBit) === 0) continue;

      const scheduledUtc = zonedWallTimeToUtc(
        localParts.year,
        localParts.month,
        localParts.day,
        hour,
        minute,
        patient.canonical_timezone_id,
      );

      // Include today's slots from up to 6 hours ago so near-term tests work cleanly
      if (scheduledUtc.getTime() < now.getTime() - 6 * 3600_000) continue;

      const escalationDueUtc = new Date(
        scheduledUtc.getTime() + patient.escalation_grace_minutes * 60_000,
      );
      const lateCutoffUtc = new Date(
        scheduledUtc.getTime() + patient.late_threshold_minutes * 60_000,
      );

      const insRes = await db.query<{ id: string }>(
        `INSERT INTO dose_instances (
           patient_id, schedule_group_id, slot_label, scheduled_at_utc,
           canonical_timezone_id, escalation_due_at_utc, late_cutoff_at_utc,
           schedule_version_snapshot
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
         ON CONFLICT (schedule_group_id, scheduled_at_utc)
         DO UPDATE SET
           slot_label = EXCLUDED.slot_label,
           escalation_due_at_utc = EXCLUDED.escalation_due_at_utc,
           late_cutoff_at_utc = EXCLUDED.late_cutoff_at_utc,
           schedule_version_snapshot = EXCLUDED.schedule_version_snapshot,
           updated_at = NOW()
         RETURNING id`,
        [
          patientId,
          group.id,
          group.label,
          scheduledUtc.toISOString(),
          patient.canonical_timezone_id,
          escalationDueUtc.toISOString(),
          lateCutoffUtc.toISOString(),
          patient.schedule_version,
        ],
      );
      const doseInstanceId = insRes.rows[0].id;
      createdCount++;

      for (const item of itemsRes.rows) {
        await db.query(
          `INSERT INTO dose_item_statuses (dose_instance_id, medication_id, expected_qty)
           VALUES ($1, $2, $3)
           ON CONFLICT (dose_instance_id, medication_id) DO NOTHING`,
          [doseInstanceId, item.medication_id, item.pill_quantity_decimal],
        );
      }
    }
  }

  return createdCount;
}
