import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { buildApp } from '../src/app.js';
import { runMigrations } from '../src/db/migrate.js';
import { pool } from '../src/db/pool.js';
import { runWatchdogTick } from '../src/services/WatchdogWorker.js';
import { LocalDiskStorageProvider } from '../src/storage/LocalDiskStorageProvider.js';

describe('NeuroCare Companion Backend — Scenarios 1 to 9 + PDPL + Safety Invariants', () => {
  let tmpStorageDir: string;
  let app: ReturnType<typeof buildApp>;

  let primaryToken: string;
  let followerToken: string;
  let followerMembershipId: string;
  let patientId: string;
  let patientDeviceId: string;
  let patientDeviceToken: string;
  let med1Id: string;
  let med2Id: string;
  let scheduleVersion = 1;

  beforeAll(async () => {
    process.env.NODE_ENV = 'test';
    await runMigrations();

    // Clean test state in isolated local dev database before running deterministic suite
    await pool.query(
      `TRUNCATE users, patient_profiles, processed_client_events RESTART IDENTITY CASCADE`,
    );

    tmpStorageDir = await fs.mkdtemp(path.join(os.tmpdir(), 'neurocare-test-'));
    app = buildApp(new LocalDiskStorageProvider(tmpStorageDir));
    await app.ready();
  });

  afterAll(async () => {
    await app.close();
    await pool.end();
    await fs.rm(tmpStorageDir, { recursive: true, force: true });
  });

  it('Health endpoint returns ok with server UTC and explicit STUB modes', async () => {
    const res = await app.inject({ method: 'GET', url: '/v1/health' });
    expect(res.statusCode).toBe(200);
    const body = res.json();
    expect(body.status).toBe('ok');
    expect(body.smsMode).toBe('STUB_NOT_SENT_REAL_SMS');
    expect(typeof body.serverUtcMs).toBe('number');
  });

  it('Scenario 1: Caregiver accounts, PDPL patient creation, QR/8-char pairing (Patient Device + Follower), RBAC & Optimistic Lock', async () => {
    // Register Primary Caregiver
    const reg1 = await app.inject({
      method: 'POST',
      url: '/v1/auth/register',
      payload: {
        email: 'lan.primary@example.com',
        fullName: 'Chị Lan (Chính)',
        password: 'Password123!',
      },
    });
    expect(reg1.statusCode).toBe(201);
    primaryToken = reg1.json().accessToken;

    // Register Follower Caregiver
    const reg2 = await app.inject({
      method: 'POST',
      url: '/v1/auth/register',
      payload: {
        email: 'minh.follower@example.com',
        fullName: 'Anh Minh (Theo dõi)',
        password: 'Password123!',
      },
    });
    expect(reg2.statusCode).toBe(201);
    followerToken = reg2.json().accessToken;

    // Create Patient Profile with explicit Vietnam PDPL consent
    const pRes = await app.inject({
      method: 'POST',
      url: '/v1/patients',
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        displayName: 'Bác Hùng',
        clinicalProfile: 'COMBINED',
        canonicalTimezoneId: 'Asia/Ho_Chi_Minh',
        escalationGraceMinutes: 15,
        lateThresholdMinutes: 30,
        pdplConsent: {
          policyVersion: '2026.1',
          grantorCapacity: 'LEGAL_GUARDIAN_CAREGIVER',
          sensitiveHealthDataAccepted: true,
          cloudCaregiverSyncAccepted: true,
          pushNotificationsAccepted: true,
        },
      },
    });
    expect(pRes.statusCode).toBe(201);
    patientId = pRes.json().patient.id;
    scheduleVersion = pRes.json().patient.schedule_version;

    // Enable SMS stub escalation on profile to test [STUB — CHƯA GỬI SMS THẬT] labeling
    const settingsRes = await app.inject({
      method: 'PATCH',
      url: `/v1/patients/${patientId}/settings`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: { smsEscalationEnabled: true },
    });
    expect(settingsRes.statusCode).toBe(200);
    scheduleVersion = settingsRes.json().patient.schedule_version;

    // Pair Patient Device via QR payload (single-use)
    const ptDev = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/pairing-tokens`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: { targetType: 'PATIENT_DEVICE' },
    });
    expect(ptDev.statusCode).toBe(201);
    const { qrPayload } = ptDev.json();

    const redeemDev = await app.inject({
      method: 'POST',
      url: '/v1/pairing/redeem',
      payload: {
        codeOrToken: qrPayload,
        deviceName: 'Samsung Bệnh nhân',
        manufacturer: 'Samsung',
        platform: 'ANDROID',
        osVersion: '14',
      },
    });
    expect(redeemDev.statusCode).toBe(201);
    patientDeviceId = redeemDev.json().deviceId;
    patientDeviceToken = redeemDev.json().deviceToken;

    // Reusing same QR token must fail (single-use)
    const reuseDev = await app.inject({
      method: 'POST',
      url: '/v1/pairing/redeem',
      payload: { codeOrToken: qrPayload },
    });
    expect(reuseDev.statusCode).toBe(409);

    // Pair Follower Caregiver via 8-char human code
    const ptFol = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/pairing-tokens`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: { targetType: 'FOLLOWER' },
    });
    expect(ptFol.statusCode).toBe(201);

    const redeemFol = await app.inject({
      method: 'POST',
      url: '/v1/pairing/redeem',
      headers: { authorization: `Bearer ${followerToken}` },
      payload: { codeOrToken: ptFol.json().humanCode },
    });
    expect(redeemFol.statusCode).toBe(201);
    followerMembershipId = redeemFol.json().membership.id;

    // RBAC check: Follower MUST NOT create medications
    const forbiddenMed = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/medications`,
      headers: { authorization: `Bearer ${followerToken}` },
      payload: {
        expectedScheduleVersion: scheduleVersion,
        name: 'Forbidden Pill',
        dosageStrength: '10mg',
      },
    });
    expect(forbiddenMed.statusCode).toBe(403);
  });

  it('Pill Appearance Change Enforcement + Optimistic Concurrency Control (409) + Scenario 4 & 9 Two-Phase Schedule Sync', async () => {
    // Create 2 medications (Levodopa + Donepezil)
    const m1 = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/medications`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        expectedScheduleVersion: scheduleVersion,
        name: 'Madopar',
        dosageStrength: '200/50mg',
        currentPillPhotoKey: `${patientId}/pill_v1.jpg`,
        currentPillPhotoSha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        mealRuleType: 'AVOID_HIGH_PROTEIN_WINDOW',
        mealOffsetMinutes: 30,
        missedDoseDoctorInstruction:
          'Bác sĩ dặn: Nếu trễ dưới 2 giờ thì uống ngay; nếu sát liều sau thì gọi khoa Thần kinh 024-xxx.',
      },
    });
    expect(m1.statusCode).toBe(201);
    med1Id = m1.json().medication.id;
    const staleVersion = scheduleVersion;
    scheduleVersion = m1.json().newScheduleVersion;

    // Stale version must fail with 409 SCHEDULE_CONFLICT (multi-caregiver conflict prevention)
    const conflictMed = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/medications`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        expectedScheduleVersion: staleVersion,
        name: 'Conflict Drug',
        dosageStrength: '5mg',
      },
    });
    expect(conflictMed.statusCode).toBe(409);
    expect(conflictMed.json().error).toBe('SCHEDULE_CONFLICT');

    // Generic/batch pill appearance change with DUPLICATE photo hash must be rejected
    const dupPhoto = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/medications/${med1Id}/appearance-change`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        expectedScheduleVersion: scheduleVersion,
        newPillPhotoKey: `${patientId}/pill_v1.jpg`,
        newPillPhotoSha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        manufacturerBatchNote: 'Lô mới Roche',
      },
    });
    expect(dupPhoto.statusCode).toBe(400);

    // Valid appearance change with NEW distinct pill photo succeeds & bumps schedule version
    const okPhoto = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/medications/${med1Id}/appearance-change`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        expectedScheduleVersion: scheduleVersion,
        newPillPhotoKey: `${patientId}/pill_v2.jpg`,
        newPillPhotoSha256: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        manufacturerBatchNote: 'Lô mới màu hồng nhạt',
        changeNote: 'Đổi hãng generic',
      },
    });
    expect(okPhoto.statusCode).toBe(200);
    expect(okPhoto.json().medication.active_appearance_version).toBe(2);
    scheduleVersion = okPhoto.json().newScheduleVersion;

    // Create 2nd medication for grouped multi-pill slot (Scenario 4)
    const m2 = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/medications`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        expectedScheduleVersion: scheduleVersion,
        name: 'Donepezil',
        dosageStrength: '5mg',
      },
    });
    expect(m2.statusCode).toBe(201);
    med2Id = m2.json().medication.id;
    scheduleVersion = m2.json().newScheduleVersion;

    // PUT grouped schedule (2 pills in 1 slot) -> must enter PENDING_APPLY (Scenario 9)
    const schedPut = await app.inject({
      method: 'PUT',
      url: `/v1/patients/${patientId}/schedule`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        expectedScheduleVersion: scheduleVersion,
        groups: [
          {
            label: 'Liều Sáng',
            localTimeHhmm: '08:00',
            daysOfWeekMask: 127,
            escalationRepeatMinutes: 10,
            items: [
              { medicationId: med1Id, pillQuantityDecimal: 1, displayOrder: 0 },
              { medicationId: med2Id, pillQuantityDecimal: 0.5, displayOrder: 1 },
            ],
          },
        ],
      },
    });
    expect(schedPut.statusCode).toBe(200);
    expect(schedPut.json().status).toBe('PENDING_APPLY');
    scheduleVersion = schedPut.json().serverScheduleVersion;
    const deploymentId = schedPut.json().deployment.id;

    // Force deployment ack_deadline into past to test Watchdog APPLY_OVERDUE alert (Scenario 9)
    await pool.query(
      `UPDATE schedule_sync_deployments SET ack_deadline_at_utc = NOW() - INTERVAL '2 minutes' WHERE id = $1`,
      [deploymentId],
    );
    const tick1 = await runWatchdogTick();
    expect(tick1.overdueScheduleDeployments).toBe(1);

    const schedGetOverdue = await app.inject({
      method: 'GET',
      url: `/v1/patients/${patientId}/schedule`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    expect(schedGetOverdue.json().syncStatus.syncBannerState).toBe('APPLY_OVERDUE');

    // Patient Device fetches snapshot and sends ACK after local SQLite + Native Alarm reschedule
    const snap = await app.inject({
      method: 'GET',
      url: '/v1/devices/schedule-snapshot',
      headers: {
        'x-device-id': patientDeviceId,
        'x-device-token': patientDeviceToken,
      },
    });
    expect(snap.statusCode).toBe(200);
    expect(snap.json().needsApply).toBe(true);
    expect(snap.json().groups[0].items.length).toBe(2);

    const ack = await app.inject({
      method: 'POST',
      url: '/v1/devices/schedule-ack',
      headers: {
        'x-device-id': patientDeviceId,
        'x-device-token': patientDeviceToken,
      },
      payload: {
        appliedVersion: scheduleVersion,
        alarmCount: 14,
        timezoneId: 'Asia/Ho_Chi_Minh',
        permissionHealth: { exactAlarmGranted: true, fullScreenIntentGranted: true },
      },
    });
    expect(ack.statusCode).toBe(200);

    const schedGetApplied = await app.inject({
      method: 'GET',
      url: `/v1/patients/${patientId}/schedule`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    expect(schedGetApplied.json().syncStatus.syncBannerState).toBe('APPLIED');
    expect(schedGetApplied.json().syncStatus.deviceAppliedVersion).toBe(scheduleVersion);
  });

  it('Scenarios 4, 6, 8 & 1: Partial confirmation, Watchdog non-accusatory wording + SMS Stub, Multi-Caregiver Claiming, Offline Re-sync & Conflict Flag', async () => {
    // Pick earliest upcoming dose instance and set its escalation_due_at_utc in past
    const doseRes = await pool.query<{ id: string }>(
      `SELECT id FROM dose_instances WHERE patient_id = $1 ORDER BY scheduled_at_utc ASC LIMIT 1`,
      [patientId],
    );
    const doseInstanceId = doseRes.rows[0].id;
    await pool.query(
      `DELETE FROM escalation_incidents WHERE dose_instance_id = $1`,
      [doseInstanceId],
    );
    await pool.query(
      `UPDATE dose_instances
       SET scheduled_at_utc = NOW() - INTERVAL '40 minutes',
           escalation_due_at_utc = NOW() - INTERVAL '10 minutes',
           late_cutoff_at_utc = NOW() - INTERVAL '5 minutes',
           watchdog_stage = 0
       WHERE id = $1`,
      [doseInstanceId],
    );

    // Scenario 4: Patient confirms ONLY med1 (Madopar), leaving med2 (Donepezil) pending
    const syncMed1 = await app.inject({
      method: 'POST',
      url: '/v1/devices/sync/outbox',
      headers: {
        'x-device-id': patientDeviceId,
        'x-device-token': patientDeviceToken,
      },
      payload: {
        events: [
          {
            clientEventId: 'evt-confirm-med1-0001',
            eventType: 'DOSE_ITEM_CONFIRM',
            doseInstanceId,
            medicationId: med1Id,
            confirmedAtUtc: new Date(Date.now() - 35 * 60_000).toISOString(),
          },
        ],
      },
    });
    expect(syncMed1.statusCode).toBe(200);
    expect(syncMed1.json().results[0].status).toBe('APPLIED');

    // Replay same event -> idempotent ALREADY_PROCESSED
    const replay = await app.inject({
      method: 'POST',
      url: '/v1/devices/sync/outbox',
      headers: {
        'x-device-id': patientDeviceId,
        'x-device-token': patientDeviceToken,
      },
      payload: {
        events: [
          {
            clientEventId: 'evt-confirm-med1-0001',
            eventType: 'DOSE_ITEM_CONFIRM',
            doseInstanceId,
            medicationId: med1Id,
            confirmedAtUtc: new Date(Date.now() - 35 * 60_000).toISOString(),
          },
        ],
      },
    });
    expect(replay.json().results[0].status).toBe('ALREADY_PROCESSED');

    // Scenarios 6 & 8: Watchdog runs without heartbeat -> escalates remaining unconfirmed pill
    const tick = await runWatchdogTick();
    expect(tick.escalatedDoses).toBe(1);

    const incRes = await app.inject({
      method: 'GET',
      url: `/v1/patients/${patientId}/incidents`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    const incident = incRes.json().incidents[0];
    expect(incident.status).toBe('OPEN');
    expect(incident.alert_message).toContain('Đã xác nhận 1/2 thuốc');
    expect(incident.alert_message).toContain('Chưa nhận được xác nhận');
    expect(incident.alert_message).toContain('kiểm tra hộp thuốc');
    expect(incident.alert_message).not.toContain('Chưa uống');
    expect(incident.alert_message).not.toContain('Bỏ liều');

    // Verify SMS Stub explicitly labeled `[STUB — CHƯA GỬI SMS THẬT]` & unreadCount + read-all
    const notifRes = await app.inject({
      method: 'GET',
      url: `/v1/patients/${patientId}/notifications`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    expect(notifRes.json().unreadCount).toBeGreaterThan(0);
    const smsNotif = notifRes
      .json()
      .notifications.find((n: { channel: string }) => n.channel === 'SMS_STUB');
    expect(smsNotif).toBeTruthy();
    expect(smsNotif.body).toContain('[STUB — CHƯA GỬI SMS THẬT]');
    expect(smsNotif.delivery_status).toBe('STUB_NOT_SENT_REAL_SMS');

    const markAll = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/notifications/read-all`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    expect(markAll.statusCode).toBe(200);
    const notifAfterRead = await app.inject({
      method: 'GET',
      url: `/v1/patients/${patientId}/notifications`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    expect(notifAfterRead.json().unreadCount).toBe(0);

    // Scenario 1: Multi-Caregiver Claiming (Follower claims -> Primary blocked from duplicate call)
    const claim1 = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/incidents/${incident.id}/claim`,
      headers: { authorization: `Bearer ${followerToken}` },
      payload: { actionLabel: 'Tôi đang gọi kiểm tra' },
    });
    expect(claim1.statusCode).toBe(200);
    expect(claim1.json().incident.status).toBe('CLAIMED');

    const claim2 = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/incidents/${incident.id}/claim`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: { actionLabel: 'Tôi đang gọi kiểm tra' },
    });
    expect(claim2.statusCode).toBe(409);
    expect(claim2.json().error).toBe('INCIDENT_ALREADY_CLAIMED');

    // Scenario 2 & 8 Conflict: Primary Caregiver overrides med2 to MISSED while patient device was offline,
    // THEN patient device syncs offline DOSE_ITEM_CONFIRM for med2 -> must flag CONFLICT_FLAGGED!
    const itemsRes = await pool.query<{ id: string; medication_id: string }>(
      `SELECT id, medication_id FROM dose_item_statuses WHERE dose_instance_id = $1`,
      [doseInstanceId],
    );
    const med1Item = itemsRes.rows.find((r) => r.medication_id === med1Id)!;
    const med2Item = itemsRes.rows.find((r) => r.medication_id === med2Id)!;

    const overrideMed2 = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/doses/${doseInstanceId}/items/${med2Item.id}/caregiver-override`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        newStatus: 'MISSED',
        reasonCode: 'PILLBOX_STILL_FULL',
        reasonNote: 'Gọi điện kiểm tra thấy còn viên Donepezil trong khay',
      },
    });
    expect(overrideMed2.statusCode).toBe(200);

    // Offline patient device reconnects and sends late confirm for med2 -> CONFLICT_FLAGGED!
    const conflictSync = await app.inject({
      method: 'POST',
      url: '/v1/devices/sync/outbox',
      headers: {
        'x-device-id': patientDeviceId,
        'x-device-token': patientDeviceToken,
      },
      payload: {
        events: [
          {
            clientEventId: 'evt-offline-conflict-med2-0002',
            eventType: 'DOSE_ITEM_CONFIRM',
            doseInstanceId,
            medicationId: med2Id,
            confirmedAtUtc: new Date(Date.now() - 30 * 60_000).toISOString(),
          },
        ],
      },
    });
    expect(conflictSync.statusCode).toBe(200);
    expect(conflictSync.json().results[0].status).toBe('CONFLICT_FLAGGED');
    expect(conflictSync.json().results[0].conflictDetected).toBe(true);

    // Scenario 2: Accidental tap override on med1 by Primary Caregiver -> works & immutable audit_logs
    const undoMed1 = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/doses/${doseInstanceId}/items/${med1Item.id}/caregiver-override`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        newStatus: 'PENDING',
        reasonCode: 'PATIENT_ACCIDENTAL_TAP',
        reasonNote: 'Bác bấm nhầm lúc tay run, mở khóa lại để uống thật',
      },
    });
    expect(undoMed1.statusCode).toBe(200);
    expect(undoMed1.json().item.is_locked_for_patient).toBe(false);

    // Verify PostgreSQL trigger enforces immutability on audit_logs
    await expect(
      pool.query(`UPDATE audit_logs SET reason_note = 'tampered'`),
    ).rejects.toThrow(/append-only and immutable/i);

    // Scenario 3: Late dose actual-time logging (NO clinical advice!)
    const lateRes = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/doses/${doseInstanceId}/items/${med1Item.id}/record-late`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: {
        actualTakenAtUtc: new Date().toISOString(),
        note: 'Bác đã hỏi bác sĩ và uống trễ',
      },
    });
    expect(lateRes.statusCode).toBe(200);
    expect(lateRes.json().item.status).toBe('TAKEN_LATE');
    expect(lateRes.json().safetyNotice).toContain('không đưa ra khuyến cáo');
  });

  it('Scenario 5 (Clock/Timezone Anomaly), Scenario 1 (Revocation 403), and PDPL Law 91/2025 Export & Delete', async () => {
    // Scenario 5: Device reports manual clock shift -> NOT auto-rescheduled until Caregiver decides
    const clkReport = await app.inject({
      method: 'POST',
      url: '/v1/devices/sync/outbox',
      headers: {
        'x-device-id': patientDeviceId,
        'x-device-token': patientDeviceToken,
      },
      payload: {
        events: [
          {
            clientEventId: 'evt-clock-shift-0003',
            eventType: 'CLOCK_ANOMALY_REPORT',
            anomalyType: 'TIMEZONE_CHANGED',
            previousTz: 'Asia/Ho_Chi_Minh',
            detectedTz: 'Asia/Tokyo',
            driftSeconds: 7200,
            autoTimeEnabled: true,
          },
        ],
      },
    });
    expect(clkReport.statusCode).toBe(200);

    const anomList = await app.inject({
      method: 'GET',
      url: `/v1/patients/${patientId}/clock-anomalies`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    const anomaly = anomList.json().anomalies[0];
    expect(anomaly.status).toBe('PENDING_CAREGIVER_DECISION');

    // Primary Caregiver approves APPLIED_NEW_TZ -> increments schedule_version & triggers PENDING_APPLY
    const decide = await app.inject({
      method: 'POST',
      url: `/v1/patients/${patientId}/clock-anomalies/${anomaly.id}/decide`,
      headers: { authorization: `Bearer ${primaryToken}` },
      payload: { decision: 'APPLIED_NEW_TZ', note: 'Gia đình đi du lịch Nhật' },
    });
    expect(decide.statusCode).toBe(200);
    expect(decide.json().newScheduleVersion).toBeGreaterThan(scheduleVersion);

    // Scenario 1: Instant Revocation of Follower Caregiver
    const rev = await app.inject({
      method: 'DELETE',
      url: `/v1/patients/${patientId}/caregivers/${followerMembershipId}`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    expect(rev.statusCode).toBe(200);

    const blockedCall = await app.inject({
      method: 'GET',
      url: `/v1/patients/${patientId}/doses`,
      headers: { authorization: `Bearer ${followerToken}` },
    });
    expect(blockedCall.statusCode).toBe(403);
    expect(blockedCall.json().error).toBe('MEMBERSHIP_REVOKED');

    // Vietnam PDPL Export & Permanent Delete
    const exp = await app.inject({
      method: 'GET',
      url: `/v1/patients/${patientId}/export`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    expect(exp.statusCode).toBe(200);
    expect(exp.json().legalBasis).toContain('91/2025/QH15');
    expect(exp.json().auditLogs.length).toBeGreaterThan(3);

    const del = await app.inject({
      method: 'DELETE',
      url: `/v1/patients/${patientId}`,
      headers: { authorization: `Bearer ${primaryToken}` },
    });
    expect(del.statusCode).toBe(200);
    expect(del.json().ok).toBe(true);
  });
});
