import type { PoolClient } from 'pg';
import { pool } from '../db/pool.js';

export interface AuditInput {
  patientId: string;
  entityType: string;
  entityId: string;
  action: string;
  actorUserId?: string | null;
  actorRole: string;
  actorDeviceId?: string | null;
  oldValue?: unknown;
  newValue?: unknown;
  reasonCode?: string | null;
  reasonNote?: string | null;
}

export async function writeAuditLog(
  input: AuditInput,
  client?: PoolClient,
): Promise<void> {
  const executor = client ?? pool;
  await executor.query(
    `INSERT INTO audit_logs (
       patient_id, entity_type, entity_id, action,
       actor_user_id, actor_role, actor_device_id,
       old_value_json, new_value_json, reason_code, reason_note
     ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)`,
    [
      input.patientId,
      input.entityType,
      input.entityId,
      input.action,
      input.actorUserId ?? null,
      input.actorRole,
      input.actorDeviceId ?? null,
      input.oldValue === undefined ? null : JSON.stringify(input.oldValue),
      input.newValue === undefined ? null : JSON.stringify(input.newValue),
      input.reasonCode ?? null,
      input.reasonNote ?? null,
    ],
  );
}
