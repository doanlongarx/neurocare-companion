import 'dotenv/config';
import path from 'node:path';

export const config = {
  port: Number(process.env.PORT ?? 3000),
  host: process.env.HOST ?? '0.0.0.0',
  databaseUrl:
    process.env.DATABASE_URL ?? 'postgres://postgres@127.0.0.1:5432/neurocare_dev',
  jwtSecret:
    process.env.JWT_SECRET ??
    'dev-only-change-in-production-neurocare-companion-secret-key-2026',
  storageDir: path.resolve(
    process.cwd(),
    process.env.STORAGE_DIR ?? './storage_local',
  ),
  watchdogIntervalMs: Number(process.env.WATCHDOG_INTERVAL_MS ?? 30000),
  scheduleAckDeadlineMinutes: Number(
    process.env.SCHEDULE_ACK_DEADLINE_MINUTES ?? 15,
  ),
  incidentClaimTtlMinutes: Number(process.env.INCIDENT_CLAIM_TTL_MINUTES ?? 15),
  firebaseServiceAccountPath: process.env.FIREBASE_SERVICE_ACCOUNT_PATH ?? '',
  smsGatewayMode: process.env.SMS_GATEWAY_MODE ?? 'STUB',
};
