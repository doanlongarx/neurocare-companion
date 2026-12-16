import fs from 'node:fs';
import { GoogleAuth } from 'google-auth-library';
import { config } from '../config.js';
import { pool } from '../db/pool.js';

export interface CaregiverPushPayload {
  patientId: string;
  eventType: string;
  /** Must NEVER contain PHI (drug names, diagnoses, dosages) */
  title: string;
  /** Must NEVER contain PHI (drug names, diagnoses, dosages) */
  body: string;
  data?: Record<string, string>;
  excludeUserId?: string;
}

export interface PatientDeviceDataPush {
  patientId: string;
  patientDeviceId: string;
  eventType: string;
  data: Record<string, string>;
}

interface FirebaseServiceAccount {
  project_id: string;
  client_email: string;
  private_key: string;
}

/**
 * Pluggable PushDispatcher:
 * - When FIREBASE_SERVICE_ACCOUNT_PATH points to a valid Firebase Service Account JSON,
 *   dispatches real FCM HTTP v1 requests.
 * - Otherwise operates cleanly in STUB mode (`STUB_NO_FCM_CREDENTIALS`) while persisting
 *   every notification into `watchdog_notifications` so mobile clients receive updates via REST pull.
 * - SMS is ALWAYS a clearly labeled STUB in Phase 1 (`[STUB — CHƯA GỬI SMS THẬT]`).
 */
export class PushDispatcher {
  private fcmAuth: GoogleAuth | null = null;
  private firebaseProjectId: string | null = null;
  private initialized = false;

  private ensureInit(): void {
    if (this.initialized) return;
    this.initialized = true;
    const saPath = config.firebaseServiceAccountPath.trim();
    if (!saPath || !fs.existsSync(saPath)) {
      return;
    }
    try {
      const raw = JSON.parse(
        fs.readFileSync(saPath, 'utf8'),
      ) as FirebaseServiceAccount;
      if (raw.project_id && raw.client_email && raw.private_key) {
        this.firebaseProjectId = raw.project_id;
        this.fcmAuth = new GoogleAuth({
          credentials: {
            client_email: raw.client_email,
            private_key: raw.private_key,
          },
          scopes: ['https://www.googleapis.com/auth/firebase.messaging'],
        });
      }
    } catch (err) {
      console.warn('[PushDispatcher] Failed loading Firebase credentials, using STUB mode:', err);
    }
  }

  public isRealFcmEnabled(): boolean {
    this.ensureInit();
    return Boolean(this.fcmAuth && this.firebaseProjectId);
  }

  private async sendFcmV1(
    devicePushToken: string,
    message: {
      notification?: { title: string; body: string };
      data: Record<string, string>;
      androidPriority?: 'HIGH' | 'NORMAL';
    },
  ): Promise<'SENT_FCM_V1' | 'FAILED_FCM_V1' | 'STUB_NO_FCM_CREDENTIALS'> {
    this.ensureInit();
    if (!this.fcmAuth || !this.firebaseProjectId) {
      return 'STUB_NO_FCM_CREDENTIALS';
    }
    try {
      const client = await this.fcmAuth.getClient();
      const accessToken = await client.getAccessToken();
      if (!accessToken.token) return 'FAILED_FCM_V1';

      const url = `https://fcm.googleapis.com/v1/projects/${this.firebaseProjectId}/messages:send`;
      const res = await fetch(url, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${accessToken.token}`,
          'Content-Type': 'application/json',
        },
        body: JSON.stringify({
          message: {
            token: devicePushToken,
            notification: message.notification,
            data: message.data,
            android: {
              priority: message.androidPriority ?? 'HIGH',
            },
          },
        }),
      });
      return res.ok ? 'SENT_FCM_V1' : 'FAILED_FCM_V1';
    } catch {
      return 'FAILED_FCM_V1';
    }
  }

  async notifyCaregivers(payload: CaregiverPushPayload): Promise<void> {
    const membersRes = await pool.query<{ user_id: string }>(
      `SELECT user_id
       FROM caregiver_memberships
       WHERE patient_id = $1 AND status = 'ACTIVE'`,
      [payload.patientId],
    );

    const dataMap: Record<string, string> = {
      eventType: payload.eventType,
      patientId: payload.patientId,
      ...(payload.data ?? {}),
    };

    for (const row of membersRes.rows) {
      if (payload.excludeUserId && row.user_id === payload.excludeUserId) {
        continue;
      }

      const tokensRes = await pool.query<{ push_token: string }>(
        `SELECT DISTINCT push_token
         FROM device_sessions
         WHERE user_id = $1
           AND revoked_at IS NULL
           AND expires_at > NOW()
           AND push_token IS NOT NULL`,
        [row.user_id],
      );

      let deliveryStatus = this.isRealFcmEnabled()
        ? 'NO_ACTIVE_PUSH_TOKEN'
        : 'STUB_NO_FCM_CREDENTIALS';

      for (const tokenRow of tokensRes.rows) {
        deliveryStatus = await this.sendFcmV1(tokenRow.push_token, {
          notification: { title: payload.title, body: payload.body },
          data: dataMap,
          androidPriority: 'HIGH',
        });
      }

      await pool.query(
        `INSERT INTO watchdog_notifications (
           patient_id, recipient_user_id, channel, event_type,
           title, body, data_json, delivery_status
         ) VALUES ($1, $2, 'FCM_PUSH', $3, $4, $5, $6, $7)`,
        [
          payload.patientId,
          row.user_id,
          payload.eventType,
          payload.title,
          payload.body,
          JSON.stringify(dataMap),
          deliveryStatus,
        ],
      );
    }
  }

  async sendDataPushToPatientDevice(
    payload: PatientDeviceDataPush,
  ): Promise<void> {
    const devRes = await pool.query<{ push_token: string | null }>(
      `SELECT push_token FROM patient_devices WHERE id = $1 AND is_active = TRUE`,
      [payload.patientDeviceId],
    );
    const pushToken = devRes.rows[0]?.push_token;
    let deliveryStatus = this.isRealFcmEnabled()
      ? 'NO_ACTIVE_PUSH_TOKEN'
      : 'STUB_NO_FCM_CREDENTIALS';

    if (pushToken) {
      deliveryStatus = await this.sendFcmV1(pushToken, {
        data: {
          eventType: payload.eventType,
          patientId: payload.patientId,
          ...payload.data,
        },
        androidPriority: 'HIGH',
      });
    }

    await pool.query(
      `INSERT INTO watchdog_notifications (
         patient_id, recipient_patient_device_id, channel, event_type,
         title, body, data_json, delivery_status
       ) VALUES ($1, $2, 'FCM_PUSH', $3, $4, $5, $6, $7)`,
      [
        payload.patientId,
        payload.patientDeviceId,
        payload.eventType,
        'SYNC_SIGNAL',
        'Đồng bộ lịch từ máy chủ',
        JSON.stringify(payload.data),
        deliveryStatus,
      ],
    );
  }

  /**
   * Phase 1 SMS Gateway is strictly a STUB — never sends real SMS.
   * Always clearly labeled `[STUB — CHƯA GỬI SMS THẬT]`.
   */
  async sendSmsEscalationStub(
    patientId: string,
    recipientUserId: string,
    eventType: string,
    messageText: string,
  ): Promise<void> {
    const labeledBody = `[STUB — CHƯA GỬI SMS THẬT] ${messageText}`;
    console.info(`[SMS_STUB] patient=${patientId} user=${recipientUserId}: ${labeledBody}`);
    await pool.query(
      `INSERT INTO watchdog_notifications (
         patient_id, recipient_user_id, channel, event_type,
         title, body, data_json, delivery_status
       ) VALUES ($1, $2, 'SMS_STUB', $3, $4, $5, $6, 'STUB_NOT_SENT_REAL_SMS')`,
      [
        patientId,
        recipientUserId,
        eventType,
        '[STUB — CHƯA GỬI SMS THẬT] Cảnh báo leo thang',
        labeledBody,
        JSON.stringify({ stub: true, realSmsSent: false }),
      ],
    );
  }
}

export const pushDispatcher = new PushDispatcher();
