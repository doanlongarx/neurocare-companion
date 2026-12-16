import crypto from 'node:crypto';
import type { FastifyReply, FastifyRequest } from 'fastify';
import jwt from 'jsonwebtoken';
import { config } from '../config.js';
import { pool } from '../db/pool.js';

export interface CaregiverAuthContext {
  userId: string;
  sessionId: string;
  fullName: string;
}

export interface PatientDeviceAuthContext {
  deviceId: string;
  patientId: string;
  deviceName: string;
  appliedScheduleVersion: number;
}

export interface MembershipContext {
  id: string;
  role: 'PRIMARY_CAREGIVER' | 'FOLLOWER';
  canConfirmOnBehalf: boolean;
}

declare module 'fastify' {
  interface FastifyRequest {
    caregiver?: CaregiverAuthContext;
    patientDevice?: PatientDeviceAuthContext;
    membership?: MembershipContext;
  }
}

export function sha256Hex(raw: string): string {
  return crypto.createHash('sha256').update(raw).digest('hex');
}

export function signAccessToken(payload: {
  userId: string;
  sessionId: string;
  fullName: string;
}): string {
  return jwt.sign(payload, config.jwtSecret, { expiresIn: '15m' });
}

/**
 * Verifies Caregiver Bearer JWT AND validates that the backing device_session has not been revoked.
 */
export async function requireCaregiverAuth(
  req: FastifyRequest,
  reply: FastifyReply,
): Promise<void> {
  const auth = req.headers.authorization;
  if (!auth?.startsWith('Bearer ')) {
    return reply.code(401).send({ error: 'UNAUTHORIZED', message: 'Thiếu token đăng nhập.' });
  }
  const token = auth.slice(7).trim();
  try {
    const decoded = jwt.verify(token, config.jwtSecret) as {
      userId: string;
      sessionId: string;
      fullName: string;
    };
    const sess = await pool.query<{ id: string }>(
      `SELECT id FROM device_sessions
       WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL AND expires_at > NOW()`,
      [decoded.sessionId, decoded.userId],
    );
    if (sess.rowCount === 0) {
      return reply.code(401).send({
        error: 'SESSION_REVOKED',
        message: 'Phiên đăng nhập đã hết hạn hoặc bị thu hồi.',
      });
    }
    await pool.query(
      `UPDATE device_sessions SET last_active_at = NOW() WHERE id = $1`,
      [decoded.sessionId],
    );
    req.caregiver = {
      userId: decoded.userId,
      sessionId: decoded.sessionId,
      fullName: decoded.fullName,
    };
  } catch {
    return reply.code(401).send({
      error: 'INVALID_TOKEN',
      message: 'Token không hợp lệ hoặc đã hết hạn.',
    });
  }
}

/**
 * Verifies active Caregiver RBAC membership for `:patientId`.
 * Returns 403 MEMBERSHIP_REVOKED immediately if access was revoked.
 */
export function requirePatientMembership(
  allowedRoles: Array<'PRIMARY_CAREGIVER' | 'FOLLOWER'> = [
    'PRIMARY_CAREGIVER',
    'FOLLOWER',
  ],
) {
  return async (req: FastifyRequest, reply: FastifyReply): Promise<void> => {
    if (!req.caregiver) {
      await requireCaregiverAuth(req, reply);
      if (reply.sent) return;
    }
    const params = req.params as { patientId?: string };
    const patientId = params.patientId;
    if (!patientId) {
      return reply.code(400).send({ error: 'MISSING_PATIENT_ID' });
    }
    const res = await pool.query<{
      id: string;
      role: 'PRIMARY_CAREGIVER' | 'FOLLOWER';
      can_confirm_on_behalf: boolean;
      status: 'ACTIVE' | 'REVOKED';
    }>(
      `SELECT id, role, can_confirm_on_behalf, status
       FROM caregiver_memberships
       WHERE patient_id = $1 AND user_id = $2`,
      [patientId, req.caregiver!.userId],
    );
    if (res.rowCount === 0) {
      return reply.code(403).send({
        error: 'FORBIDDEN_NOT_MEMBER',
        message: 'Tài khoản không thuộc nhóm chăm sóc bệnh nhân này.',
      });
    }
    const m = res.rows[0];
    if (m.status === 'REVOKED') {
      return reply.code(403).send({
        error: 'MEMBERSHIP_REVOKED',
        message: 'Quyền truy cập hồ sơ bệnh nhân này đã bị thu hồi.',
      });
    }
    if (!allowedRoles.includes(m.role)) {
      return reply.code(403).send({
        error: 'INSUFFICIENT_ROLE',
        message: 'Thao tác này chỉ dành cho Người chăm sóc chính.',
      });
    }
    req.membership = {
      id: m.id,
      role: m.role,
      canConfirmOnBehalf: m.can_confirm_on_behalf,
    };
  };
}

/**
 * Verifies long-lived Patient Device credentials (`X-Device-Id`, `X-Device-Token`).
 * Passively updates `last_seen_at_utc` on every successful call (Scenario 6).
 */
export async function requirePatientDeviceAuth(
  req: FastifyRequest,
  reply: FastifyReply,
): Promise<void> {
  const deviceId = String(req.headers['x-device-id'] ?? '').trim();
  const deviceToken = String(req.headers['x-device-token'] ?? '').trim();
  if (!deviceId || !deviceToken) {
    return reply.code(401).send({
      error: 'DEVICE_UNAUTHORIZED',
      message: 'Thiếu thông tin xác thực máy bệnh nhân.',
    });
  }
  const hash = sha256Hex(deviceToken);
  const res = await pool.query<{
    id: string;
    patient_id: string;
    device_name: string;
    applied_schedule_version: number;
  }>(
    `SELECT id, patient_id, device_name, applied_schedule_version
     FROM patient_devices
     WHERE id = $1 AND device_token_hash = $2 AND is_active = TRUE`,
    [deviceId, hash],
  );
  if (res.rowCount === 0) {
    return reply.code(401).send({
      error: 'DEVICE_REVOKED_OR_INVALID',
      message: 'Thiết bị bệnh nhân chưa ghép đôi hoặc đã bị hủy liên kết.',
    });
  }
  const d = res.rows[0];
  await pool.query(
    `UPDATE patient_devices SET last_seen_at_utc = NOW(), updated_at = NOW() WHERE id = $1`,
    [d.id],
  );
  req.patientDevice = {
    deviceId: d.id,
    patientId: d.patient_id,
    deviceName: d.device_name,
    appliedScheduleVersion: d.applied_schedule_version,
  };
}
