import crypto from 'node:crypto';
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { pool, withTransaction } from '../db/pool.js';
import {
  requireCaregiverAuth,
  requirePatientMembership,
  sha256Hex,
} from '../middleware/auth.js';
import { writeAuditLog } from '../services/AuditService.js';
import { pushDispatcher } from '../services/PushDispatcher.js';

const HUMAN_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

function generateHumanCode(): string {
  const bytes = crypto.randomBytes(8);
  let out = '';
  for (let i = 0; i < 8; i++) {
    out += HUMAN_ALPHABET[bytes[i] % HUMAN_ALPHABET.length];
    if (i === 3) out += '-';
  }
  return out;
}

const createPatientSchema = z.object({
  displayName: z.string().min(1).max(100),
  clinicalProfile: z.enum(['PD', 'AD', 'COMBINED']),
  countryCode: z.string().default('VN'),
  localeCode: z.string().default('vi_VN'),
  canonicalTimezoneId: z.string().default('Asia/Ho_Chi_Minh'),
  confirmationPolicy: z
    .enum(['PATIENT_SELF', 'CAREGIVER_ONLY', 'PHOTO_ASSISTED'])
    .default('PATIENT_SELF'),
  escalationGraceMinutes: z.number().int().min(1).max(240).default(20),
  lateThresholdMinutes: z.number().int().min(5).max(360).default(30),
  emergencyContacts: z
    .array(
      z.object({
        label: z.string(),
        phone: z.string(),
        type: z.enum(['CAREGIVER', 'DOCTOR', 'PHARMACIST', 'LOCAL_EMERGENCY']),
      }),
    )
    .default([]),
  pdplConsent: z.object({
    policyVersion: z.string().min(1),
    grantorCapacity: z.enum(['SELF', 'LEGAL_GUARDIAN_CAREGIVER']),
    sensitiveHealthDataAccepted: z.literal(true),
    cloudCaregiverSyncAccepted: z.literal(true),
    pushNotificationsAccepted: z.boolean(),
  }),
});

const updatePatientSettingsSchema = z.object({
  displayName: z.string().min(1).max(100).optional(),
  clinicalProfile: z.enum(['PD', 'AD', 'COMBINED']).optional(),
  confirmationPolicy: z
    .enum(['PATIENT_SELF', 'CAREGIVER_ONLY', 'PHOTO_ASSISTED'])
    .optional(),
  escalationGraceMinutes: z.number().int().min(1).max(240).optional(),
  lateThresholdMinutes: z.number().int().min(5).max(360).optional(),
  smsEscalationEnabled: z.boolean().optional(),
  accessibilityConfig: z
    .object({
      gestureType: z.enum(['SINGLE_TAP', 'HOLD', 'SWIPE']),
      holdDurationMs: z.number().int().min(300).max(1500),
      fontScaleLevel: z.enum(['LARGE', 'EXTRA_LARGE', 'MAX']),
      sundowningEnabled: z.boolean(),
      sundowningStart: z.string(),
      sundowningEnd: z.string(),
      hapticEnabled: z.boolean(),
      stepByStepMultiPill: z.boolean(),
    })
    .optional(),
  emergencyContacts: z
    .array(
      z.object({
        label: z.string(),
        phone: z.string(),
        type: z.enum(['CAREGIVER', 'DOCTOR', 'PHARMACIST', 'LOCAL_EMERGENCY']),
      }),
    )
    .optional(),
});

const createPairingTokenSchema = z.object({
  targetType: z.enum(['PATIENT_DEVICE', 'PRIMARY_CAREGIVER', 'FOLLOWER']),
});

const redeemPairingSchema = z.object({
  codeOrToken: z.string().min(6),
  // Used when redeeming as PATIENT_DEVICE
  deviceName: z.string().max(100).optional(),
  manufacturer: z.string().max(100).optional(),
  platform: z.enum(['ANDROID', 'IOS']).optional(),
  osVersion: z.string().max(50).optional(),
  appVersion: z.string().max(30).optional(),
  pushToken: z.string().optional(),
});

export async function pairingRoutes(app: FastifyInstance): Promise<void> {
  // List all patients monitored by current caregiver
  app.get(
    '/v1/patients',
    { preHandler: requireCaregiverAuth },
    async (req) => {
      const res = await pool.query(
        `SELECT
           pp.*,
           cm.role AS my_role,
           cm.can_confirm_on_behalf,
           (
             SELECT json_build_object(
               'id', pd.id,
               'deviceName', pd.device_name,
               'platform', pd.platform,
               'osVersion', pd.os_version,
               'appliedScheduleVersion', pd.applied_schedule_version,
               'lastSeenAtUtc', pd.last_seen_at_utc,
               'lastSyncAtUtc', pd.last_sync_at_utc,
               'permissionHealth', pd.permission_health_json,
               'clockStatus', pd.clock_status
             )
             FROM patient_devices pd
             WHERE pd.patient_id = pp.id AND pd.is_active = TRUE
             ORDER BY pd.last_seen_at_utc DESC
             LIMIT 1
           ) AS active_device
         FROM caregiver_memberships cm
         JOIN patient_profiles pp ON pp.id = cm.patient_id AND pp.deleted_at IS NULL
         WHERE cm.user_id = $1 AND cm.status = 'ACTIVE'
         ORDER BY pp.created_at DESC`,
        [req.caregiver!.userId],
      );
      return { patients: res.rows };
    },
  );

  // Create patient profile + record PDPL consent + bind creator as PRIMARY_CAREGIVER
  app.post(
    '/v1/patients',
    { preHandler: requireCaregiverAuth },
    async (req, reply) => {
      const parsed = createPatientSchema.safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({
          error: 'VALIDATION_ERROR',
          details: parsed.error.flatten(),
        });
      }
      const d = parsed.data;
      const defaultAccessibility =
        d.clinicalProfile === 'AD'
          ? {
              gestureType: 'SINGLE_TAP',
              holdDurationMs: 500,
              fontScaleLevel: 'EXTRA_LARGE',
              sundowningEnabled: true,
              sundowningStart: '16:30',
              sundowningEnd: '06:00',
              hapticEnabled: true,
              stepByStepMultiPill: true,
            }
          : {
              gestureType: 'HOLD',
              holdDurationMs: 800,
              fontScaleLevel: 'LARGE',
              sundowningEnabled: d.clinicalProfile === 'COMBINED',
              sundowningStart: '16:30',
              sundowningEnd: '06:00',
              hapticEnabled: true,
              stepByStepMultiPill: d.clinicalProfile === 'COMBINED',
            };

      const patient = await withTransaction(async (client) => {
        const pRes = await client.query<{ id: string }>(
          `INSERT INTO patient_profiles (
             display_name, clinical_profile, country_code, locale_code,
             canonical_timezone_id, confirmation_policy,
             escalation_grace_minutes, late_threshold_minutes,
             accessibility_config_json, emergency_contacts_json,
             last_schedule_editor_name
           ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)
           RETURNING *`,
          [
            d.displayName.trim(),
            d.clinicalProfile,
            d.countryCode,
            d.localeCode,
            d.canonicalTimezoneId,
            d.confirmationPolicy,
            d.escalationGraceMinutes,
            d.lateThresholdMinutes,
            JSON.stringify(defaultAccessibility),
            JSON.stringify(d.emergencyContacts),
            req.caregiver!.fullName,
          ],
        );
        const created = pRes.rows[0];

        await client.query(
          `INSERT INTO caregiver_memberships (
             patient_id, user_id, role, can_confirm_on_behalf, status
           ) VALUES ($1, $2, 'PRIMARY_CAREGIVER', TRUE, 'ACTIVE')`,
          [created.id, req.caregiver!.userId],
        );

        await client.query(
          `INSERT INTO consent_records (
             patient_id, granted_by_user_id, grantor_capacity, policy_version, consent_scope_json
           ) VALUES ($1, $2, $3, $4, $5)`,
          [
            created.id,
            req.caregiver!.userId,
            d.pdplConsent.grantorCapacity,
            d.pdplConsent.policyVersion,
            JSON.stringify(d.pdplConsent),
          ],
        );

        await writeAuditLog(
          {
            patientId: created.id,
            entityType: 'PATIENT_PROFILE',
            entityId: created.id,
            action: 'PATIENT_CREATED_WITH_PDPL_CONSENT',
            actorUserId: req.caregiver!.userId,
            actorRole: 'PRIMARY_CAREGIVER',
            newValue: {
              clinicalProfile: d.clinicalProfile,
              confirmationPolicy: d.confirmationPolicy,
              policyVersion: d.pdplConsent.policyVersion,
            },
          },
          client,
        );
        return created;
      });

      return reply.code(201).send({ patient });
    },
  );

  // Update patient accessibility / clinical / escalation settings (PRIMARY_CAREGIVER only)
  app.patch(
    '/v1/patients/:patientId/settings',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
    async (req, reply) => {
      const { patientId } = req.params as { patientId: string };
      const parsed = updatePatientSettingsSchema.safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({
          error: 'VALIDATION_ERROR',
          details: parsed.error.flatten(),
        });
      }
      const d = parsed.data;
      const updated = await withTransaction(async (client) => {
        const res = await client.query(
          `UPDATE patient_profiles
           SET display_name = COALESCE($2, display_name),
               clinical_profile = COALESCE($3, clinical_profile),
               confirmation_policy = COALESCE($4, confirmation_policy),
               escalation_grace_minutes = COALESCE($5, escalation_grace_minutes),
               late_threshold_minutes = COALESCE($6, late_threshold_minutes),
               sms_escalation_enabled = COALESCE($7, sms_escalation_enabled),
               accessibility_config_json = COALESCE($8::jsonb, accessibility_config_json),
               emergency_contacts_json = COALESCE($9::jsonb, emergency_contacts_json),
               schedule_version = schedule_version + 1,
               last_schedule_editor_name = $10,
               updated_at = NOW()
           WHERE id = $1 AND deleted_at IS NULL
           RETURNING *`,
          [
            patientId,
            d.displayName ?? null,
            d.clinicalProfile ?? null,
            d.confirmationPolicy ?? null,
            d.escalationGraceMinutes ?? null,
            d.lateThresholdMinutes ?? null,
            d.smsEscalationEnabled ?? null,
            d.accessibilityConfig ? JSON.stringify(d.accessibilityConfig) : null,
            d.emergencyContacts ? JSON.stringify(d.emergencyContacts) : null,
            req.caregiver!.fullName,
          ],
        );
        await writeAuditLog(
          {
            patientId,
            entityType: 'PATIENT_SETTINGS',
            entityId: patientId,
            action: 'PATIENT_SETTINGS_UPDATED',
            actorUserId: req.caregiver!.userId,
            actorRole: req.membership!.role,
            newValue: d,
          },
          client,
        );
        return res.rows[0];
      });
      return { patient: updated };
    },
  );

  // Generate 10-minute single-use QR payload + 8-char human invite code (PRIMARY_CAREGIVER only)
  app.post(
    '/v1/patients/:patientId/pairing-tokens',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
    async (req, reply) => {
      const { patientId } = req.params as { patientId: string };
      const parsed = createPairingTokenSchema.safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({ error: 'VALIDATION_ERROR' });
      }
      const rawToken = crypto.randomBytes(24).toString('base64url');
      const humanCode = generateHumanCode();
      const expiresAt = new Date(Date.now() + 10 * 60_000);

      await pool.query(
        `INSERT INTO pairing_tokens (
           patient_id, token_hash, human_code, target_type, created_by, expires_at
         ) VALUES ($1, $2, $3, $4, $5, $6)`,
        [
          patientId,
          sha256Hex(rawToken),
          humanCode,
          parsed.data.targetType,
          req.caregiver!.userId,
          expiresAt,
        ],
      );

      await writeAuditLog({
        patientId,
        entityType: 'PAIRING_TOKEN',
        entityId: humanCode,
        action: 'PAIRING_TOKEN_ISSUED',
        actorUserId: req.caregiver!.userId,
        actorRole: 'PRIMARY_CAREGIVER',
        newValue: { targetType: parsed.data.targetType, expiresAt },
      });

      return reply.code(201).send({
        targetType: parsed.data.targetType,
        humanCode,
        qrPayload: JSON.stringify({
          app: 'neurocare_companion',
          v: 1,
          token: rawToken,
          code: humanCode,
          targetType: parsed.data.targetType,
        }),
        expiresAtUtc: expiresAt.toISOString(),
      });
    },
  );

  // Redeem pairing token or 8-char code:
  // - If targetType == PATIENT_DEVICE: no caregiver JWT needed; returns long-lived deviceId + deviceToken.
  // - If targetType == PRIMARY_CAREGIVER | FOLLOWER: requires Caregiver Bearer JWT.
  app.post('/v1/pairing/redeem', async (req, reply) => {
    const parsed = redeemPairingSchema.safeParse(req.body);
    if (!parsed.success) {
      return reply.code(400).send({
        error: 'VALIDATION_ERROR',
        details: parsed.error.flatten(),
      });
    }

    // Accept either raw QR JSON, raw token, or 8-char human code
    let lookupToken: string | null = null;
    let lookupCode: string | null = null;
    const rawInput = parsed.data.codeOrToken.trim();
    if (rawInput.startsWith('{')) {
      try {
        const obj = JSON.parse(rawInput) as { token?: string; code?: string };
        lookupToken = obj.token ?? null;
        lookupCode = obj.code?.toUpperCase() ?? null;
      } catch {
        return reply.code(400).send({ error: 'INVALID_QR_PAYLOAD' });
      }
    } else if (/^[A-Za-z0-9]{4}-?[A-Za-z0-9]{4}$/.test(rawInput)) {
      const clean = rawInput.replace('-', '').toUpperCase();
      lookupCode = `${clean.slice(0, 4)}-${clean.slice(4)}`;
    } else {
      lookupToken = rawInput;
    }

    const tokenRes = await pool.query<{
      id: string;
      patient_id: string;
      target_type: 'PATIENT_DEVICE' | 'PRIMARY_CAREGIVER' | 'FOLLOWER';
      used_at: Date | null;
      expires_at: Date;
    }>(
      `SELECT id, patient_id, target_type, used_at, expires_at
       FROM pairing_tokens
       WHERE ($1::text IS NOT NULL AND token_hash = $1)
          OR ($2::text IS NOT NULL AND human_code = $2)`,
      [lookupToken ? sha256Hex(lookupToken) : null, lookupCode],
    );

    if (tokenRes.rowCount === 0) {
      return reply.code(404).send({
        error: 'PAIRING_CODE_NOT_FOUND',
        message: 'Mã ghép đôi không tồn tại.',
      });
    }
    const tokenRow = tokenRes.rows[0];
    if (tokenRow.used_at) {
      return reply.code(409).send({
        error: 'PAIRING_CODE_ALREADY_USED',
        message: 'Mã ghép đôi này đã được sử dụng.',
      });
    }
    if (tokenRow.expires_at.getTime() <= Date.now()) {
      return reply.code(410).send({
        error: 'PAIRING_CODE_EXPIRED',
        message: 'Mã ghép đôi đã hết hạn (hiệu lực 10 phút). Vui lòng tạo mã mới.',
      });
    }

    if (tokenRow.target_type === 'PATIENT_DEVICE') {
      const rawDeviceToken = crypto.randomBytes(36).toString('base64url');
      const result = await withTransaction(async (client) => {
        const mark = await client.query(
          `UPDATE pairing_tokens
           SET used_at = NOW(), used_by_label = $2
           WHERE id = $1 AND used_at IS NULL
           RETURNING id`,
          [tokenRow.id, parsed.data.deviceName ?? 'Patient Android'],
        );
        if (mark.rowCount === 0) {
          throw new Error('ALREADY_USED');
        }

        const devRes = await client.query<{ id: string }>(
          `INSERT INTO patient_devices (
             patient_id, device_name, manufacturer, platform, os_version, app_version,
             device_token_hash, push_token, applied_schedule_version, last_seen_at_utc
           ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,0,NOW())
           RETURNING id`,
          [
            tokenRow.patient_id,
            parsed.data.deviceName ?? 'Máy Bệnh nhân',
            parsed.data.manufacturer ?? 'unknown',
            parsed.data.platform ?? 'ANDROID',
            parsed.data.osVersion ?? 'unknown',
            parsed.data.appVersion ?? '0.1.0',
            sha256Hex(rawDeviceToken),
            parsed.data.pushToken ?? null,
          ],
        );

        const patientRow = await client.query(
          `SELECT * FROM patient_profiles WHERE id = $1`,
          [tokenRow.patient_id],
        );

        await writeAuditLog(
          {
            patientId: tokenRow.patient_id,
            entityType: 'PATIENT_DEVICE',
            entityId: devRes.rows[0].id,
            action: 'PATIENT_DEVICE_PAIRED',
            actorRole: 'PATIENT_DEVICE',
            actorDeviceId: devRes.rows[0].id,
            newValue: {
              deviceName: parsed.data.deviceName ?? 'Máy Bệnh nhân',
              platform: parsed.data.platform ?? 'ANDROID',
            },
          },
          client,
        );

        return {
          deviceId: devRes.rows[0].id,
          deviceToken: rawDeviceToken,
          patient: patientRow.rows[0],
        };
      });

      await pushDispatcher.notifyCaregivers({
        patientId: tokenRow.patient_id,
        eventType: 'PATIENT_DEVICE_PAIRED',
        title: 'Đã ghép đôi máy bệnh nhân thành công',
        body: `Thiết bị "${parsed.data.deviceName ?? 'Máy Bệnh nhân'}" vừa kết nối vào hồ sơ chăm sóc.`,
        data: { deviceId: result.deviceId },
      });

      return reply.code(201).send({
        targetType: 'PATIENT_DEVICE',
        ...result,
      });
    }

    // Caregiver pairing requires Caregiver JWT
    await requireCaregiverAuth(req, reply);
    if (reply.sent) return;

    const membership = await withTransaction(async (client) => {
      const mark = await client.query(
        `UPDATE pairing_tokens
         SET used_at = NOW(), used_by_label = $2
         WHERE id = $1 AND used_at IS NULL
         RETURNING id`,
        [tokenRow.id, req.caregiver!.fullName],
      );
      if (mark.rowCount === 0) throw new Error('ALREADY_USED');

      const mRes = await client.query(
        `INSERT INTO caregiver_memberships (
           patient_id, user_id, role, can_confirm_on_behalf, status
         ) VALUES ($1, $2, $3, $4, 'ACTIVE')
         ON CONFLICT (patient_id, user_id)
         DO UPDATE SET role = EXCLUDED.role, status = 'ACTIVE', revoked_at = NULL, revoked_by = NULL
         RETURNING *`,
        [
          tokenRow.patient_id,
          req.caregiver!.userId,
          tokenRow.target_type,
          tokenRow.target_type === 'PRIMARY_CAREGIVER',
        ],
      );

      await writeAuditLog(
        {
          patientId: tokenRow.patient_id,
          entityType: 'CAREGIVER_MEMBERSHIP',
          entityId: mRes.rows[0].id,
          action: 'CAREGIVER_JOINED_VIA_PAIRING',
          actorUserId: req.caregiver!.userId,
          actorRole: tokenRow.target_type,
          newValue: {
            fullName: req.caregiver!.fullName,
            role: tokenRow.target_type,
          },
        },
        client,
      );

      return mRes.rows[0];
    });

    await pushDispatcher.notifyCaregivers({
      patientId: tokenRow.patient_id,
      eventType: 'CAREGIVER_JOINED',
      title: 'Thành viên chăm sóc mới tham gia',
      body: `${req.caregiver!.fullName} vừa tham gia nhóm chăm sóc với vai trò ${tokenRow.target_type === 'PRIMARY_CAREGIVER' ? 'Người chăm sóc chính' : 'Người theo dõi'}.`,
      excludeUserId: req.caregiver!.userId,
    });

    return reply.code(201).send({
      targetType: tokenRow.target_type,
      patientId: tokenRow.patient_id,
      membership,
    });
  });

  // List caregivers for a patient
  app.get(
    '/v1/patients/:patientId/caregivers',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER', 'FOLLOWER']) },
    async (req) => {
      const { patientId } = req.params as { patientId: string };
      const res = await pool.query(
        `SELECT cm.id, cm.user_id, u.full_name, u.email, u.phone,
                cm.role, cm.can_confirm_on_behalf, cm.status, cm.created_at, cm.revoked_at
         FROM caregiver_memberships cm
         JOIN users u ON u.id = cm.user_id
         WHERE cm.patient_id = $1
         ORDER BY cm.status ASC, cm.role DESC, cm.created_at ASC`,
        [patientId],
      );
      return { caregivers: res.rows };
    },
  );

  // Update caregiver role or can_confirm_on_behalf (PRIMARY_CAREGIVER only)
  app.patch(
    '/v1/patients/:patientId/caregivers/:membershipId',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
    async (req, reply) => {
      const { patientId, membershipId } = req.params as {
        patientId: string;
        membershipId: string;
      };
      const parsed = z
        .object({
          role: z.enum(['PRIMARY_CAREGIVER', 'FOLLOWER']).optional(),
          canConfirmOnBehalf: z.boolean().optional(),
        })
        .safeParse(req.body);
      if (!parsed.success) {
        return reply.code(400).send({ error: 'VALIDATION_ERROR' });
      }

      const targetRes = await pool.query<{
        id: string;
        user_id: string;
        role: string;
      }>(
        `SELECT id, user_id, role FROM caregiver_memberships
         WHERE id = $1 AND patient_id = $2 AND status = 'ACTIVE'`,
        [membershipId, patientId],
      );
      if (targetRes.rowCount === 0) {
        return reply.code(404).send({ error: 'MEMBERSHIP_NOT_FOUND' });
      }
      const target = targetRes.rows[0];
      if (target.role === 'PRIMARY_CAREGIVER' && parsed.data.role === 'FOLLOWER') {
        const countPrimary = await pool.query<{ cnt: string }>(
          `SELECT COUNT(*) AS cnt FROM caregiver_memberships
           WHERE patient_id = $1 AND role = 'PRIMARY_CAREGIVER' AND status = 'ACTIVE'`,
          [patientId],
        );
        if (Number(countPrimary.rows[0].cnt) <= 1) {
          return reply.code(409).send({
            error: 'LAST_PRIMARY_CAREGIVER',
            message: 'Hồ sơ phải có ít nhất 1 Người chăm sóc chính đang hoạt động.',
          });
        }
      }

      const updated = await pool.query(
        `UPDATE caregiver_memberships
         SET role = COALESCE($3, role),
             can_confirm_on_behalf = COALESCE($4, can_confirm_on_behalf)
         WHERE id = $1 AND patient_id = $2
         RETURNING *`,
        [
          membershipId,
          patientId,
          parsed.data.role ?? null,
          parsed.data.canConfirmOnBehalf ?? null,
        ],
      );

      await writeAuditLog({
        patientId,
        entityType: 'CAREGIVER_MEMBERSHIP',
        entityId: membershipId,
        action: 'CAREGIVER_ROLE_UPDATED',
        actorUserId: req.caregiver!.userId,
        actorRole: 'PRIMARY_CAREGIVER',
        oldValue: { role: target.role },
        newValue: parsed.data,
      });

      return { membership: updated.rows[0] };
    },
  );

  // Instant Revocation of Caregiver Access (Scenario 1)
  app.delete(
    '/v1/patients/:patientId/caregivers/:membershipId',
    { preHandler: requirePatientMembership(['PRIMARY_CAREGIVER']) },
    async (req, reply) => {
      const { patientId, membershipId } = req.params as {
        patientId: string;
        membershipId: string;
      };

      const targetRes = await pool.query<{
        id: string;
        user_id: string;
        role: string;
      }>(
        `SELECT id, user_id, role FROM caregiver_memberships
         WHERE id = $1 AND patient_id = $2 AND status = 'ACTIVE'`,
        [membershipId, patientId],
      );
      if (targetRes.rowCount === 0) {
        return reply.code(404).send({ error: 'MEMBERSHIP_NOT_FOUND' });
      }
      const target = targetRes.rows[0];
      if (target.role === 'PRIMARY_CAREGIVER') {
        const countPrimary = await pool.query<{ cnt: string }>(
          `SELECT COUNT(*) AS cnt FROM caregiver_memberships
           WHERE patient_id = $1 AND role = 'PRIMARY_CAREGIVER' AND status = 'ACTIVE'`,
          [patientId],
        );
        if (Number(countPrimary.rows[0].cnt) <= 1) {
          return reply.code(409).send({
            error: 'LAST_PRIMARY_CAREGIVER',
            message: 'Không thể thu hồi Người chăm sóc chính cuối cùng.',
          });
        }
      }

      await withTransaction(async (client) => {
        await client.query(
          `UPDATE caregiver_memberships
           SET status = 'REVOKED', revoked_by = $3, revoked_at = NOW()
           WHERE id = $1 AND patient_id = $2`,
          [membershipId, patientId, req.caregiver!.userId],
        );

        // If user has no other active patients, revoke push tokens cleanly;
        // membership check already immediately blocks all endpoints with 403 MEMBERSHIP_REVOKED.
        await writeAuditLog(
          {
            patientId,
            entityType: 'CAREGIVER_MEMBERSHIP',
            entityId: membershipId,
            action: 'CAREGIVER_ACCESS_REVOKED',
            actorUserId: req.caregiver!.userId,
            actorRole: 'PRIMARY_CAREGIVER',
            oldValue: { userId: target.user_id, role: target.role, status: 'ACTIVE' },
            newValue: { status: 'REVOKED' },
          },
          client,
        );
      });

      return { ok: true, revokedMembershipId: membershipId };
    },
  );
}
