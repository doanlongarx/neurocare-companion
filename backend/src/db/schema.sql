-- NeuroCare Companion — Phase 1 PostgreSQL 16 Schema
-- Strictly adheres to Phase 0 Implementation Plan (Scenarios 1-9 & Vietnam PDPL 91/2025/QH15)

CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- 1. Caregiver accounts
CREATE TABLE IF NOT EXISTS users (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  email TEXT UNIQUE,
  phone TEXT UNIQUE,
  full_name TEXT NOT NULL,
  password_hash TEXT NOT NULL,
  locale_code TEXT NOT NULL DEFAULT 'vi_VN',
  country_code TEXT NOT NULL DEFAULT 'VN',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT users_contact_check CHECK (email IS NOT NULL OR phone IS NOT NULL)
);

-- 2. Revocable caregiver device sessions & push tokens
CREATE TABLE IF NOT EXISTS device_sessions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  refresh_token_hash TEXT NOT NULL UNIQUE,
  device_name TEXT NOT NULL DEFAULT 'Android Device',
  platform TEXT NOT NULL DEFAULT 'ANDROID' CHECK (platform IN ('ANDROID', 'IOS', 'OTHER')),
  push_token TEXT,
  revoked_at TIMESTAMPTZ,
  expires_at TIMESTAMPTZ NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_active_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_device_sessions_user ON device_sessions(user_id) WHERE revoked_at IS NULL;

-- 3. Patient clinical profiles (single source of truth for schedule_version)
CREATE TABLE IF NOT EXISTS patient_profiles (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  display_name TEXT NOT NULL,
  clinical_profile TEXT NOT NULL CHECK (clinical_profile IN ('PD', 'AD', 'COMBINED')),
  country_code TEXT NOT NULL DEFAULT 'VN',
  locale_code TEXT NOT NULL DEFAULT 'vi_VN',
  canonical_timezone_id TEXT NOT NULL DEFAULT 'Asia/Ho_Chi_Minh',
  schedule_version INT NOT NULL DEFAULT 1,
  last_schedule_editor_name TEXT,
  confirmation_policy TEXT NOT NULL DEFAULT 'PATIENT_SELF' CHECK (
    confirmation_policy IN ('PATIENT_SELF', 'CAREGIVER_ONLY', 'PHOTO_ASSISTED')
  ),
  escalation_grace_minutes INT NOT NULL DEFAULT 20 CHECK (escalation_grace_minutes BETWEEN 1 AND 240),
  late_threshold_minutes INT NOT NULL DEFAULT 30 CHECK (late_threshold_minutes BETWEEN 5 AND 360),
  accessibility_config_json JSONB NOT NULL DEFAULT '{
    "gestureType": "HOLD",
    "holdDurationMs": 800,
    "fontScaleLevel": "LARGE",
    "sundowningEnabled": true,
    "sundowningStart": "16:30",
    "sundowningEnd": "06:00",
    "hapticEnabled": true,
    "stepByStepMultiPill": false
  }'::jsonb,
  emergency_contacts_json JSONB NOT NULL DEFAULT '[]'::jsonb,
  sms_escalation_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  deleted_at TIMESTAMPTZ
);

-- 4. Independent Patient Device identities (long-lived, tracks applied_schedule_version & last_seen_at_utc)
CREATE TABLE IF NOT EXISTS patient_devices (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  device_name TEXT NOT NULL,
  manufacturer TEXT NOT NULL DEFAULT 'unknown',
  platform TEXT NOT NULL CHECK (platform IN ('ANDROID', 'IOS')),
  os_version TEXT NOT NULL DEFAULT 'unknown',
  app_version TEXT NOT NULL DEFAULT '0.1.0',
  device_token_hash TEXT NOT NULL UNIQUE,
  push_token TEXT,
  applied_schedule_version INT NOT NULL DEFAULT 0,
  last_seen_at_utc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_sync_at_utc TIMESTAMPTZ,
  permission_health_json JSONB NOT NULL DEFAULT '{}'::jsonb,
  clock_status TEXT NOT NULL DEFAULT 'NORMAL' CHECK (clock_status IN ('NORMAL', 'REVIEW_REQUIRED')),
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_patient_devices_patient ON patient_devices(patient_id) WHERE is_active = TRUE;

-- 5. Caregiver RBAC memberships (PRIMARY_CAREGIVER / FOLLOWER)
CREATE TABLE IF NOT EXISTS caregiver_memberships (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  role TEXT NOT NULL CHECK (role IN ('PRIMARY_CAREGIVER', 'FOLLOWER')),
  can_confirm_on_behalf BOOLEAN NOT NULL DEFAULT FALSE,
  status TEXT NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE', 'REVOKED')),
  invited_by UUID REFERENCES users(id),
  revoked_by UUID REFERENCES users(id),
  revoked_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (patient_id, user_id)
);
CREATE INDEX IF NOT EXISTS idx_memberships_patient_active ON caregiver_memberships(patient_id) WHERE status = 'ACTIVE';

-- 6. Single-use QR & 8-char human pairing tokens (TTL 10 minutes)
CREATE TABLE IF NOT EXISTS pairing_tokens (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  token_hash TEXT NOT NULL UNIQUE,
  human_code TEXT NOT NULL UNIQUE,
  target_type TEXT NOT NULL CHECK (target_type IN ('PATIENT_DEVICE', 'PRIMARY_CAREGIVER', 'FOLLOWER')),
  created_by UUID NOT NULL REFERENCES users(id),
  expires_at TIMESTAMPTZ NOT NULL,
  used_at TIMESTAMPTZ,
  used_by_label TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 7. Medications & appearance history (for generic/batch color/shape change alert)
CREATE TABLE IF NOT EXISTS medications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  dosage_strength TEXT NOT NULL,
  form_type TEXT NOT NULL DEFAULT 'VIEN_NEN',
  active_appearance_version INT NOT NULL DEFAULT 1,
  current_pill_photo_key TEXT,
  current_pill_photo_sha256 TEXT,
  current_pack_photo_key TEXT,
  manufacturer_batch_note TEXT,
  appearance_changed_at TIMESTAMPTZ,
  meal_rule_type TEXT NOT NULL DEFAULT 'NONE' CHECK (
    meal_rule_type IN ('NONE', 'BEFORE_MEAL', 'AFTER_MEAL', 'AVOID_HIGH_PROTEIN_WINDOW')
  ),
  meal_offset_minutes INT NOT NULL DEFAULT 0,
  missed_dose_doctor_instruction TEXT,
  instruction_updated_by UUID REFERENCES users(id),
  instruction_updated_at TIMESTAMPTZ,
  is_archived BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_medications_patient ON medications(patient_id) WHERE is_archived = FALSE;

CREATE TABLE IF NOT EXISTS medication_media_versions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  medication_id UUID NOT NULL REFERENCES medications(id) ON DELETE CASCADE,
  appearance_version INT NOT NULL,
  pill_photo_key TEXT NOT NULL,
  pill_photo_sha256 TEXT NOT NULL,
  pack_photo_key TEXT,
  manufacturer_batch_note TEXT,
  change_note TEXT,
  confirmed_by_caregiver_id UUID REFERENCES users(id),
  confirmed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (medication_id, appearance_version)
);

-- 8. Grouped medication slots (1 Alarm per slot, N independent medications inside)
CREATE TABLE IF NOT EXISTS schedule_groups (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  label TEXT NOT NULL,
  local_time_hhmm TEXT NOT NULL CHECK (local_time_hhmm ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'),
  days_of_week_mask INT NOT NULL DEFAULT 127,
  voice_recording_key TEXT,
  voice_sha256 TEXT,
  escalation_repeat_minutes INT NOT NULL DEFAULT 10,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS schedule_group_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  schedule_group_id UUID NOT NULL REFERENCES schedule_groups(id) ON DELETE CASCADE,
  medication_id UUID NOT NULL REFERENCES medications(id) ON DELETE CASCADE,
  pill_quantity_decimal NUMERIC(5,2) NOT NULL CHECK (pill_quantity_decimal > 0),
  display_order INT NOT NULL DEFAULT 0,
  UNIQUE (schedule_group_id, medication_id)
);

-- 9. Two-Phase Remote Schedule Sync tracking (Scenario 9)
CREATE TABLE IF NOT EXISTS schedule_sync_deployments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  patient_device_id UUID REFERENCES patient_devices(id) ON DELETE SET NULL,
  target_version INT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('PENDING_APPLY', 'APPLIED', 'APPLY_OVERDUE', 'SUPERSEDED')),
  created_by UUID REFERENCES users(id),
  created_at_utc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  ack_deadline_at_utc TIMESTAMPTZ NOT NULL,
  acked_at_utc TIMESTAMPTZ,
  reported_alarm_count INT,
  overdue_alert_sent_at TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS idx_schedule_sync_pending
  ON schedule_sync_deployments(ack_deadline_at_utc)
  WHERE status = 'PENDING_APPLY';

-- 10. Materialized expected doses & independent per-pill statuses (Scenarios 2, 3, 4, 6, 8)
CREATE TABLE IF NOT EXISTS dose_instances (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  schedule_group_id UUID NOT NULL REFERENCES schedule_groups(id) ON DELETE CASCADE,
  slot_label TEXT NOT NULL,
  scheduled_at_utc TIMESTAMPTZ NOT NULL,
  canonical_timezone_id TEXT NOT NULL,
  escalation_due_at_utc TIMESTAMPTZ NOT NULL,
  late_cutoff_at_utc TIMESTAMPTZ NOT NULL,
  aggregate_status TEXT NOT NULL DEFAULT 'PENDING' CHECK (
    aggregate_status IN ('PENDING', 'PARTIALLY_CONFIRMED', 'CONFIRMED', 'TAKEN_LATE', 'MISSED', 'OVERRIDDEN')
  ),
  watchdog_stage INT NOT NULL DEFAULT 0,
  needs_conflict_review BOOLEAN NOT NULL DEFAULT FALSE,
  schedule_version_snapshot INT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (schedule_group_id, scheduled_at_utc)
);
CREATE INDEX IF NOT EXISTS idx_dose_instances_watchdog
  ON dose_instances(escalation_due_at_utc)
  WHERE aggregate_status IN ('PENDING', 'PARTIALLY_CONFIRMED');

CREATE TABLE IF NOT EXISTS dose_item_statuses (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  dose_instance_id UUID NOT NULL REFERENCES dose_instances(id) ON DELETE CASCADE,
  medication_id UUID NOT NULL REFERENCES medications(id) ON DELETE CASCADE,
  expected_qty NUMERIC(5,2) NOT NULL,
  status TEXT NOT NULL DEFAULT 'PENDING' CHECK (
    status IN (
      'PENDING',
      'CONFIRMED_BY_PATIENT',
      'CONFIRMED_BY_CAREGIVER',
      'TAKEN_LATE',
      'MISSED',
      'SKIPPED_PER_DOCTOR'
    )
  ),
  actual_taken_at_utc TIMESTAMPTZ,
  confirmed_at_utc TIMESTAMPTZ,
  synced_at_utc TIMESTAMPTZ,
  synced_late BOOLEAN NOT NULL DEFAULT FALSE,
  is_locked_for_patient BOOLEAN NOT NULL DEFAULT FALSE,
  proof_photo_key TEXT,
  last_client_event_id TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (dose_instance_id, medication_id)
);

-- Idempotency table for offline outbox events (Scenario 8)
CREATE TABLE IF NOT EXISTS processed_client_events (
  client_event_id TEXT PRIMARY KEY,
  patient_device_id UUID NOT NULL REFERENCES patient_devices(id) ON DELETE CASCADE,
  event_type TEXT NOT NULL,
  result_status TEXT NOT NULL,
  processed_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 11. Multi-Caregiver Escalation Incident Claiming (Scenarios 1 & 8)
CREATE TABLE IF NOT EXISTS escalation_incidents (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  dose_instance_id UUID NOT NULL REFERENCES dose_instances(id) ON DELETE CASCADE,
  status TEXT NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN', 'CLAIMED', 'REOPENED', 'RESOLVED')),
  alert_message TEXT NOT NULL,
  last_seen_at_snapshot TIMESTAMPTZ,
  claimed_by_user_id UUID REFERENCES users(id),
  claimed_by_name TEXT,
  claimed_at_utc TIMESTAMPTZ,
  claim_action_label TEXT,
  claim_expires_at_utc TIMESTAMPTZ,
  resolved_by_user_id UUID REFERENCES users(id),
  resolved_at_utc TIMESTAMPTZ,
  resolution_type TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_one_active_incident_per_dose
  ON escalation_incidents(dose_instance_id)
  WHERE status IN ('OPEN', 'CLAIMED', 'REOPENED');

-- 12. Timezone / Manual Clock Anomaly Events (Scenario 5)
CREATE TABLE IF NOT EXISTS clock_anomaly_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  patient_device_id UUID NOT NULL REFERENCES patient_devices(id) ON DELETE CASCADE,
  anomaly_type TEXT NOT NULL CHECK (
    anomaly_type IN ('TIMEZONE_CHANGED', 'MANUAL_CLOCK_SHIFT', 'AUTO_TIME_DISABLED_AFTER_REBOOT')
  ),
  previous_tz TEXT NOT NULL,
  detected_tz TEXT NOT NULL,
  drift_seconds INT NOT NULL DEFAULT 0,
  auto_time_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  status TEXT NOT NULL DEFAULT 'PENDING_CAREGIVER_DECISION' CHECK (
    status IN ('PENDING_CAREGIVER_DECISION', 'KEPT_OLD_TZ', 'APPLIED_NEW_TZ')
  ),
  decided_by UUID REFERENCES users(id),
  decided_at_utc TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 13. Simple 1-Tap Symptom Logs (NO proprietary "Hauser" name)
CREATE TABLE IF NOT EXISTS symptom_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  logged_at_utc TIMESTAMPTZ NOT NULL,
  category TEXT NOT NULL CHECK (category IN ('PD_MOTOR', 'AD_BEHAVIOR_SLEEP')),
  state_code TEXT NOT NULL CHECK (
    state_code IN ('ON', 'OFF', 'DYSKINESIA', 'CALM', 'RESTLESS_SUNDOWNING', 'POOR_SLEEP')
  ),
  note TEXT,
  logged_by_role TEXT NOT NULL CHECK (logged_by_role IN ('PATIENT', 'PRIMARY_CAREGIVER', 'FOLLOWER')),
  client_event_id TEXT UNIQUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 14. Immutable Audit Logs (Append-only protected by PostgreSQL trigger)
CREATE TABLE IF NOT EXISTS audit_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL,
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  action TEXT NOT NULL,
  actor_user_id UUID,
  actor_role TEXT NOT NULL,
  actor_device_id TEXT,
  old_value_json JSONB,
  new_value_json JSONB,
  reason_code TEXT,
  reason_note TEXT,
  created_at_utc TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_audit_logs_patient ON audit_logs(patient_id, created_at_utc DESC);

CREATE OR REPLACE FUNCTION prevent_audit_logs_mutation()
RETURNS TRIGGER AS $$
BEGIN
  RAISE EXCEPTION 'audit_logs is append-only and immutable';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_audit_logs_no_update ON audit_logs;
CREATE TRIGGER trg_audit_logs_no_update
  BEFORE UPDATE OR DELETE ON audit_logs
  FOR EACH ROW EXECUTE FUNCTION prevent_audit_logs_mutation();

-- 15. Vietnam PDPL (Law 91/2025/QH15) Explicit Consent Records
CREATE TABLE IF NOT EXISTS consent_records (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  granted_by_user_id UUID REFERENCES users(id),
  grantor_capacity TEXT NOT NULL CHECK (grantor_capacity IN ('SELF', 'LEGAL_GUARDIAN_CAREGIVER')),
  policy_version TEXT NOT NULL,
  consent_scope_json JSONB NOT NULL,
  granted_at_utc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  revoked_at_utc TIMESTAMPTZ
);

-- 16. PHI-Free Push & SMS-Stub Notification Log (also serves as REST inbox for Caregiver/Patient polling)
CREATE TABLE IF NOT EXISTS watchdog_notifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id UUID NOT NULL REFERENCES patient_profiles(id) ON DELETE CASCADE,
  recipient_user_id UUID REFERENCES users(id) ON DELETE CASCADE,
  recipient_patient_device_id UUID REFERENCES patient_devices(id) ON DELETE CASCADE,
  channel TEXT NOT NULL CHECK (channel IN ('FCM_PUSH', 'SMS_STUB')),
  event_type TEXT NOT NULL,
  title TEXT NOT NULL,
  body TEXT NOT NULL,
  data_json JSONB NOT NULL DEFAULT '{}'::jsonb,
  delivery_status TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  read_at TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS idx_notifications_user ON watchdog_notifications(recipient_user_id, created_at DESC);
