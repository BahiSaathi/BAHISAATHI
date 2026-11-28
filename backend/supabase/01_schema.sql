BEGIN;

CREATE TABLE bahi.alembic_version (
    version_num VARCHAR(32) NOT NULL, 
    CONSTRAINT alembic_version_pkc PRIMARY KEY (version_num)
);

-- Running upgrade  -> 17cd065ff8c5

CREATE TABLE bahi.audit_log (
    tenant_id UUID NOT NULL, 
    seq BIGINT NOT NULL, 
    actor_user_id UUID, 
    actor_device_id UUID, 
    speaker_hint_user_id UUID, 
    speaker_hint_score VARCHAR(16), 
    action VARCHAR(48) NOT NULL, 
    channel VARCHAR(8) NOT NULL, 
    decision VARCHAR(16) NOT NULL, 
    deny_reason VARCHAR(64), 
    target_type VARCHAR(32), 
    target_id VARCHAR(64), 
    risk_flags VARCHAR(32)[], 
    detail JSONB, 
    transcript_redacted TEXT, 
    prev_hash BYTEA, 
    row_hash BYTEA NOT NULL, 
    occurred_at TIMESTAMP WITH TIME ZONE NOT NULL, 
    recorded_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    PRIMARY KEY (tenant_id, seq)
);

COMMENT ON TABLE bahi.audit_log IS 'Append-only. App role has SELECT, INSERT only. Hash-chained per tenant so tampering is detectable.';

CREATE INDEX ix_audit_log_action ON bahi.audit_log (tenant_id, action);

CREATE INDEX ix_audit_log_tenant_recorded ON bahi.audit_log (tenant_id, recorded_at);

CREATE TABLE bahi.change_log (
    tenant_id UUID NOT NULL, 
    server_seq BIGINT NOT NULL, 
    entity_type VARCHAR(40) NOT NULL, 
    entity_id UUID NOT NULL, 
    op VARCHAR(16) NOT NULL, 
    payload JSONB NOT NULL, 
    committed_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    PRIMARY KEY (tenant_id, server_seq)
);

COMMENT ON TABLE bahi.change_log IS 'Pull feed. Serve only up to the safe high-water mark; sequence values are claimed before commit.';

CREATE INDEX ix_change_log_committed ON bahi.change_log (committed_at);

CREATE INDEX ix_change_log_tenant_seq ON bahi.change_log (tenant_id, server_seq);

CREATE TABLE bahi.otp_request (
    id UUID NOT NULL, 
    phone_bidx BYTEA NOT NULL, 
    code_salt BYTEA NOT NULL, 
    code_hash BYTEA NOT NULL, 
    attempts SMALLINT DEFAULT 0 NOT NULL, 
    max_attempts SMALLINT DEFAULT 5 NOT NULL, 
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    expires_at TIMESTAMP WITH TIME ZONE NOT NULL, 
    consumed_at TIMESTAMP WITH TIME ZONE, 
    sender VARCHAR(32) NOT NULL, 
    delivery_ref VARCHAR(120), 
    purpose VARCHAR(24) DEFAULT 'SIGN_IN' NOT NULL, 
    ip_hash BYTEA, 
    requests_in_window INTEGER DEFAULT 1 NOT NULL, 
    PRIMARY KEY (id), 
    CONSTRAINT ck_otp_attempts_nonneg CHECK (attempts >= 0)
);

COMMENT ON TABLE bahi.otp_request IS 'Pre-auth. Deliberately outside RLS; holds no plaintext.';

CREATE INDEX ix_otp_request_phone_created ON bahi.otp_request (phone_bidx, created_at);

CREATE TABLE bahi.phone_directory (
    phone_bidx BYTEA NOT NULL, 
    tenant_id UUID NOT NULL, 
    user_id UUID NOT NULL, 
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    PRIMARY KEY (phone_bidx)
);

COMMENT ON TABLE bahi.phone_directory IS 'Pre-auth lookup. Deliberately outside RLS because sign-in must resolve a phone to a shop before any tenant is known.';

CREATE UNIQUE INDEX uq_phone_directory_bidx ON bahi.phone_directory (phone_bidx);

CREATE TABLE bahi.shop (
    id UUID NOT NULL, 
    name VARCHAR(200) NOT NULL, 
    timezone VARCHAR(64) DEFAULT 'Asia/Kolkata' NOT NULL, 
    day_cutover_hour SMALLINT DEFAULT 0 NOT NULL, 
    default_credit_limit_paise BIGINT DEFAULT 0 NOT NULL, 
    large_amount_threshold_paise BIGINT DEFAULT 500000 NOT NULL, 
    max_offline_days SMALLINT DEFAULT 14 NOT NULL, 
    speaker_id_enabled BOOLEAN DEFAULT false NOT NULL, 
    audio_retention_days SMALLINT DEFAULT 0 NOT NULL, 
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    PRIMARY KEY (id), 
    CONSTRAINT ck_shop_audio_retention CHECK (audio_retention_days >= 0), 
    CONSTRAINT ck_shop_cutover CHECK (day_cutover_hour >= 0 AND day_cutover_hour < 24), 
    CONSTRAINT ck_shop_default_limit_nonneg CHECK (default_credit_limit_paise >= 0)
);

COMMENT ON TABLE bahi.shop IS 'One row per shop. This id is the tenant_id on every other table.';

CREATE TABLE bahi.sync_envelope (
    tenant_id UUID NOT NULL, 
    idempotency_key UUID NOT NULL, 
    device_id UUID NOT NULL, 
    envelope_type VARCHAR(40) NOT NULL, 
    content_hash BYTEA NOT NULL, 
    result VARCHAR(20) NOT NULL, 
    txn_id UUID, 
    reason VARCHAR(64), 
    received_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    PRIMARY KEY (tenant_id, idempotency_key)
);

COMMENT ON TABLE bahi.sync_envelope IS 'Idempotency record for sync/push.';

CREATE INDEX ix_sync_envelope_device ON bahi.sync_envelope (tenant_id, device_id);

CREATE TABLE bahi.app_user (
    tenant_id UUID NOT NULL, 
    id UUID NOT NULL, 
    role VARCHAR(16) NOT NULL, 
    display_name VARCHAR(120) NOT NULL, 
    phone_enc BYTEA, 
    phone_bidx BYTEA, 
    pin_hash VARCHAR(255), 
    status VARCHAR(16) DEFAULT 'ACTIVE' NOT NULL, 
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    removed_at TIMESTAMP WITH TIME ZONE, 
    PRIMARY KEY (tenant_id, id), 
    CONSTRAINT ck_app_user_role CHECK (role IN ('OWNER','HELPER')), 
    CONSTRAINT ck_app_user_status CHECK (status IN ('ACTIVE','REMOVED')), 
    CONSTRAINT fk_app_user_shop FOREIGN KEY(tenant_id) REFERENCES bahi.shop (id)
);

CREATE INDEX ix_app_user_phone_bidx ON bahi.app_user (phone_bidx);

CREATE UNIQUE INDEX uq_app_user_one_active_owner ON bahi.app_user (tenant_id) WHERE role = 'OWNER' AND status = 'ACTIVE';

CREATE TABLE bahi.assertion_nonce (
    tenant_id UUID NOT NULL, 
    nonce VARCHAR(64) NOT NULL, 
    device_id UUID NOT NULL, 
    used_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    PRIMARY KEY (tenant_id, nonce), 
    CONSTRAINT fk_nonce_shop FOREIGN KEY(tenant_id) REFERENCES bahi.shop (id)
);

CREATE INDEX ix_assertion_nonce_used_at ON bahi.assertion_nonce (used_at);

CREATE TABLE bahi.device (
    tenant_id UUID NOT NULL, 
    id UUID NOT NULL, 
    user_id UUID NOT NULL, 
    public_key_der BYTEA NOT NULL, 
    seq_prefix VARCHAR(1) NOT NULL, 
    kind VARCHAR(16) DEFAULT 'PERSONAL' NOT NULL, 
    model VARCHAR(120), 
    os_version VARCHAR(60), 
    app_version VARCHAR(32), 
    last_sync_at TIMESTAMP WITH TIME ZONE, 
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    revoked_at TIMESTAMP WITH TIME ZONE, 
    revoked_by_user_id UUID, 
    PRIMARY KEY (tenant_id, id), 
    CONSTRAINT ck_device_kind CHECK (kind IN ('PERSONAL','SHARED')), 
    CONSTRAINT ck_device_seq_prefix CHECK (seq_prefix ~ '^[A-Z]$'), 
    CONSTRAINT fk_device_user FOREIGN KEY(tenant_id, user_id) REFERENCES bahi.app_user (tenant_id, id), 
    CONSTRAINT fk_device_shop FOREIGN KEY(tenant_id) REFERENCES bahi.shop (id)
);

CREATE UNIQUE INDEX uq_device_seq_prefix ON bahi.device (tenant_id, seq_prefix);

CREATE TABLE bahi.refresh_token (
    tenant_id UUID NOT NULL, 
    id UUID NOT NULL, 
    device_id UUID NOT NULL, 
    user_id UUID NOT NULL, 
    token_hash BYTEA NOT NULL, 
    family_id UUID NOT NULL, 
    generation INTEGER DEFAULT 1 NOT NULL, 
    issued_at TIMESTAMP WITH TIME ZONE DEFAULT now() NOT NULL, 
    expires_at TIMESTAMP WITH TIME ZONE NOT NULL, 
    rotated_at TIMESTAMP WITH TIME ZONE, 
    revoked_at TIMESTAMP WITH TIME ZONE, 
    PRIMARY KEY (tenant_id, id), 
    CONSTRAINT fk_refresh_device FOREIGN KEY(tenant_id, device_id) REFERENCES bahi.device (tenant_id, id), 
    CONSTRAINT fk_refresh_shop FOREIGN KEY(tenant_id) REFERENCES bahi.shop (id)
);

CREATE INDEX ix_refresh_token_hash ON bahi.refresh_token (token_hash);

INSERT INTO bahi.alembic_version (version_num) VALUES ('17cd065ff8c5') RETURNING bahi.alembic_version.version_num;

-- Running upgrade 17cd065ff8c5 -> 0002_rls_and_grants

CREATE SEQUENCE IF NOT EXISTS bahi.change_log_server_seq AS BIGINT;

ALTER TABLE bahi.change_log ALTER COLUMN server_seq SET DEFAULT nextval('bahi.change_log_server_seq');

CREATE SEQUENCE IF NOT EXISTS bahi.audit_log_seq_fallback AS BIGINT;

ALTER TABLE bahi.shop ENABLE ROW LEVEL SECURITY;

ALTER TABLE bahi.shop FORCE ROW LEVEL SECURITY;

CREATE POLICY shop_tenant_select ON bahi.shop
              FOR SELECT TO bahisaathi_app
              USING (id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY shop_tenant_insert ON bahi.shop
              FOR INSERT TO bahisaathi_app
              WITH CHECK (id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY shop_tenant_update ON bahi.shop
                  FOR UPDATE TO bahisaathi_app
                  USING (id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                  WITH CHECK (id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY shop_tenant_delete ON bahi.shop
                  FOR DELETE TO bahisaathi_app
                  USING (id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

ALTER TABLE bahi.app_user ENABLE ROW LEVEL SECURITY;

ALTER TABLE bahi.app_user FORCE ROW LEVEL SECURITY;

CREATE POLICY app_user_tenant_select ON bahi.app_user
              FOR SELECT TO bahisaathi_app
              USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY app_user_tenant_insert ON bahi.app_user
              FOR INSERT TO bahisaathi_app
              WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY app_user_tenant_update ON bahi.app_user
                  FOR UPDATE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                  WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY app_user_tenant_delete ON bahi.app_user
                  FOR DELETE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

ALTER TABLE bahi.device ENABLE ROW LEVEL SECURITY;

ALTER TABLE bahi.device FORCE ROW LEVEL SECURITY;

CREATE POLICY device_tenant_select ON bahi.device
              FOR SELECT TO bahisaathi_app
              USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY device_tenant_insert ON bahi.device
              FOR INSERT TO bahisaathi_app
              WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY device_tenant_update ON bahi.device
                  FOR UPDATE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                  WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY device_tenant_delete ON bahi.device
                  FOR DELETE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

ALTER TABLE bahi.assertion_nonce ENABLE ROW LEVEL SECURITY;

ALTER TABLE bahi.assertion_nonce FORCE ROW LEVEL SECURITY;

CREATE POLICY assertion_nonce_tenant_select ON bahi.assertion_nonce
              FOR SELECT TO bahisaathi_app
              USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY assertion_nonce_tenant_insert ON bahi.assertion_nonce
              FOR INSERT TO bahisaathi_app
              WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY assertion_nonce_tenant_update ON bahi.assertion_nonce
                  FOR UPDATE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                  WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY assertion_nonce_tenant_delete ON bahi.assertion_nonce
                  FOR DELETE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

ALTER TABLE bahi.refresh_token ENABLE ROW LEVEL SECURITY;

ALTER TABLE bahi.refresh_token FORCE ROW LEVEL SECURITY;

CREATE POLICY refresh_token_tenant_select ON bahi.refresh_token
              FOR SELECT TO bahisaathi_app
              USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY refresh_token_tenant_insert ON bahi.refresh_token
              FOR INSERT TO bahisaathi_app
              WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY refresh_token_tenant_update ON bahi.refresh_token
                  FOR UPDATE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                  WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY refresh_token_tenant_delete ON bahi.refresh_token
                  FOR DELETE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

ALTER TABLE bahi.audit_log ENABLE ROW LEVEL SECURITY;

ALTER TABLE bahi.audit_log FORCE ROW LEVEL SECURITY;

CREATE POLICY audit_log_tenant_select ON bahi.audit_log
              FOR SELECT TO bahisaathi_app
              USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY audit_log_tenant_insert ON bahi.audit_log
              FOR INSERT TO bahisaathi_app
              WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

ALTER TABLE bahi.change_log ENABLE ROW LEVEL SECURITY;

ALTER TABLE bahi.change_log FORCE ROW LEVEL SECURITY;

CREATE POLICY change_log_tenant_select ON bahi.change_log
              FOR SELECT TO bahisaathi_app
              USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY change_log_tenant_insert ON bahi.change_log
              FOR INSERT TO bahisaathi_app
              WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

ALTER TABLE bahi.sync_envelope ENABLE ROW LEVEL SECURITY;

ALTER TABLE bahi.sync_envelope FORCE ROW LEVEL SECURITY;

CREATE POLICY sync_envelope_tenant_select ON bahi.sync_envelope
              FOR SELECT TO bahisaathi_app
              USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY sync_envelope_tenant_insert ON bahi.sync_envelope
              FOR INSERT TO bahisaathi_app
              WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY sync_envelope_tenant_update ON bahi.sync_envelope
                  FOR UPDATE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                  WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE POLICY sync_envelope_tenant_delete ON bahi.sync_envelope
                  FOR DELETE TO bahisaathi_app
                  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

GRANT SELECT, INSERT, UPDATE, DELETE ON bahi.shop TO bahisaathi_app;

GRANT SELECT, INSERT, UPDATE, DELETE ON bahi.app_user TO bahisaathi_app;

GRANT SELECT, INSERT, UPDATE, DELETE ON bahi.device TO bahisaathi_app;

GRANT SELECT, INSERT, UPDATE, DELETE ON bahi.assertion_nonce TO bahisaathi_app;

GRANT SELECT, INSERT, UPDATE, DELETE ON bahi.refresh_token TO bahisaathi_app;

GRANT SELECT, INSERT ON bahi.audit_log TO bahisaathi_app;

GRANT SELECT, INSERT ON bahi.change_log TO bahisaathi_app;

GRANT SELECT, INSERT, UPDATE, DELETE ON bahi.sync_envelope TO bahisaathi_app;

GRANT SELECT, INSERT, UPDATE, DELETE ON bahi.phone_directory TO bahisaathi_app;

GRANT SELECT, INSERT, UPDATE, DELETE ON bahi.otp_request TO bahisaathi_app;

GRANT USAGE, SELECT ON SEQUENCE bahi.change_log_server_seq TO bahisaathi_app;

GRANT USAGE, SELECT ON SEQUENCE bahi.audit_log_seq_fallback TO bahisaathi_app;

REVOKE ALL ON bahi.alembic_version FROM bahisaathi_app;

UPDATE bahi.alembic_version SET version_num='0002_rls_and_grants' WHERE bahi.alembic_version.version_num = '17cd065ff8c5';

COMMIT;

