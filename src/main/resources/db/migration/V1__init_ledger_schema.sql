CREATE SCHEMA IF NOT EXISTS ledger;
SET search_path TO ledger, public;

CREATE TABLE ledger.accounts (
    id  UUID PRIMARY KEY,
    owner_id UUID NOT NULL,
    holder_name VARCHAR(150) NOT NULL,
    currency CHAR(3) NOT NULL,
    available_balance BIGINT NOT NULL DEFAULT 0,
    reserved_balance BIGINT NOT NULL DEFAULT 0,
    status VARCHAR(20) NOT NULL default 'ACTIVE',
    version BIGINT NOT NULL default 0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_accounts_id_currency UNIQUE (id, currency),
    CONSTRAINT chk_accounts_currency_upper CHECK (currency = UPPER(currency)),
    CONSTRAINT chk_accounts_available_nonneg CHECK (available_balance >= 0),
    CONSTRAINT chk_accounts_reserved_nonneg CHECK (reserved_balance >= 0),
    CONSTRAINT chk_account_status CHECK (status IN ('ACTIVE', 'FROZEN', 'CLOSED'))
);

CREATE TABLE ledger.transfer (
    id UUID PRIMARY KEY,
    idempotency_key VARCHAR(120) NOT NULL,
    from_account_id UUID NOT NULL,
    to_account_id UUID NOT NULL,
    source_amount BIGINT NOT NULL,
    source_currency CHAR(3) NOT NULL,
    target_amount BIGINT NOT NULL,
    target_currency CHAR(3) NOT NULL,
    fx_rate NUMERIC(19,8) NOT NULL DEFAULT 1.00000000,
    status VARCHAR(20) NOT NULL DEFAULT 'PENDING',
    risk_status VARCHAR(20) NOT NULL DEFAULT 'PENDING',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_transfers_idempotency UNIQUE (idempotency_key),
    CONSTRAINT chk_transfers_distinct_accounts CHECK (from_account_id <> to_account_id),
    CONSTRAINT chk_transfers_source_amount_pos CHECK (source_amount > 0),
    CONSTRAINT chk_transfers_target_amount_pos CHECK (target_amount > 0),
    CONSTRAINT chk_transfers_fx_rate_pos CHECK (fx_rate > 0),
    CONSTRAINT chk_transfers_source_curr_upper CHECK (source_currency = UPPER(source_currency)),
    CONSTRAINT chk_transfers_target_curr_upper CHECK (target_currency = UPPER(target_currency)),
    CONSTRAINT chk_transfers_status CHECK (status IN ('PENDING', 'RESERVED', 'SETTLED', 'REJECTED', 'REVERSED')),
    CONSTRAINT chk_transfers_risk_status CHECK (risk_status IN ('PENDING', 'APPROVED', 'FLAGGED', 'REJECTED')),

    CONSTRAINT fk_transfers_from_account
        FOREIGN KEY (from_account_id, source_currency)
            REFERENCES ledger.accounts (id, currency),
    CONSTRAINT fk_transfers_to_account
        FOREIGN KEY (to_account_id, target_currency)
            REFERENCES ledger.accounts (id, currency)
);


CREATE TABLE ledger.ledger_entries (
                                       id UUID PRIMARY KEY,
                                       journal_id UUID NOT NULL,
                                       transfer_id UUID REFERENCES ledger.transfer (id),
                                       account_id UUID NOT NULL,
                                       entry_type VARCHAR(10) NOT NULL,
                                       amount BIGINT NOT NULL,
                                       currency CHAR(3) NOT NULL,
                                       description VARCHAR(255),
                                       created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

                                       CONSTRAINT chk_ledger_entries_type CHECK (entry_type IN ('DEBIT', 'CREDIT')),
                                       CONSTRAINT chk_ledger_entries_amount_pos CHECK (amount > 0),
                                       CONSTRAINT chk_ledger_entries_currency_upper CHECK (currency = UPPER(currency)),

                                       CONSTRAINT fk_ledger_entries_account_currency
                                           FOREIGN KEY (account_id, currency)
                                               REFERENCES ledger.accounts (id, currency)
);


CREATE TABLE ledger.idempotency_keys (
                                         idempotency_key VARCHAR(120) PRIMARY KEY,
                                         owner_id UUID NOT NULL,
                                         request_hash VARCHAR(128) NOT NULL,
                                         transfer_id UUID REFERENCES ledger.transfer (id),
                                         response_status INT,
                                         response_body TEXT,
                                         created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
                                         expires_at TIMESTAMPTZ NOT NULL
);

CREATE TABLE ledger.outbox_events (
                                      id UUID PRIMARY KEY,
                                      aggregate_type VARCHAR(50) NOT NULL,
                                      aggregate_id UUID NOT NULL,
                                      event_type VARCHAR(80) NOT NULL,
                                      payload JSONB NOT NULL,
                                      correlation_id VARCHAR(120),
                                      status VARCHAR(20) NOT NULL DEFAULT 'PENDING',
                                      created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
                                      published_at TIMESTAMPTZ,

                                      CONSTRAINT chk_outbox_status CHECK (status IN ('PENDING', 'PUBLISHED', 'FAILED'))
);

CREATE INDEX idx_accounts_owner_id ON ledger.accounts (owner_id);
CREATE INDEX idx_transfers_from_account ON ledger.transfer (from_account_id);
CREATE INDEX idx_transfers_to_account ON ledger.transfer (to_account_id);
CREATE INDEX idx_ledger_entries_journal_id ON ledger.ledger_entries (journal_id);
CREATE INDEX idx_ledger_entries_transfer_id ON ledger.ledger_entries (transfer_id);
CREATE INDEX idx_ledger_entries_account_id ON ledger.ledger_entries (account_id);
CREATE INDEX idx_idempotency_keys_owner_id ON ledger.idempotency_keys (owner_id);
CREATE INDEX idx_outbox_events_pending ON ledger.outbox_events (created_at) WHERE status = 'PENDING';

CREATE OR REPLACE FUNCTION ledger.check_journal_balanced()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
v_journal_id UUID;
    v_unbalanced_count INT;
BEGIN
    v_journal_id := COALESCE(NEW.journal_id, OLD.journal_id);

SELECT COUNT(*)
INTO v_unbalanced_count
FROM (
         SELECT currency
         FROM ledger.ledger_entries
         WHERE journal_id = v_journal_id
         GROUP BY currency
         HAVING COALESCE(SUM(CASE WHEN entry_type = 'DEBIT' THEN amount ELSE 0 END), 0)
                    <> COALESCE(SUM(CASE WHEN entry_type = 'CREDIT' THEN amount ELSE 0 END), 0)
     ) imbalanced;

IF v_unbalanced_count > 0 THEN
        RAISE EXCEPTION 'Journal % has unbalanced DEBIT and CREDIT totals', v_journal_id;
END IF;

RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER trg_check_journal_balanced
AFTER INSERT OR UPDATE OR DELETE ON ledger.ledger_entries
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW
    EXECUTE FUNCTION ledger.check_journal_balanced();