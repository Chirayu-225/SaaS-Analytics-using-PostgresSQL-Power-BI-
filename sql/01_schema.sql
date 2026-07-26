-- =============================================================================
-- SaaS Product Analytics — Schema & Load
-- 01_schema.sql
-- =============================================================================
-- Run order: this file first, then 02_analytics.sql, then 03_refresh.sql.
-- Target: PostgreSQL 14+
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 0. Extensions
-- -----------------------------------------------------------------------------

-- pg_trgm enables fast ILIKE / similarity searches on text columns
-- (not required for core analytics but useful for ad-hoc exploration)
CREATE EXTENSION IF NOT EXISTS pg_trgm;


-- -----------------------------------------------------------------------------
-- 1. Tables
-- -----------------------------------------------------------------------------

DROP TABLE IF EXISTS events        CASCADE;
DROP TABLE IF EXISTS subscriptions CASCADE;
DROP TABLE IF EXISTS users         CASCADE;

CREATE TABLE users (
    user_id             INTEGER     PRIMARY KEY,
    signup_date         DATE        NOT NULL,
    -- acquisition_channel is intentionally nullable:
    -- ~3% of rows have NULL here (UTM/CRM tracking gaps injected at generation).
    -- Downstream views use COALESCE(acquisition_channel, 'unknown').
    acquisition_channel TEXT,
    country             TEXT        NOT NULL
);

CREATE TABLE events (
    event_id        INTEGER     PRIMARY KEY,
    user_id         INTEGER     NOT NULL  REFERENCES users(user_id),
    event_name      TEXT        NOT NULL,
    -- TIMESTAMP (no time zone) matches the ISO strings the generator outputs.
    event_timestamp TIMESTAMP   NOT NULL,

    -- event_name is constrained to the known funnel vocabulary.
    -- Add new event types here when extending the product simulation.
    CONSTRAINT chk_event_name CHECK (event_name IN (
        'signed_up',
        'completed_onboarding',
        'activated_core_feature',
        'invited_teammate',
        'upgraded_plan',
        'login'
    ))
);

CREATE TABLE subscriptions (
    subscription_id INTEGER PRIMARY KEY,
    user_id         INTEGER NOT NULL REFERENCES users(user_id),
    plan            TEXT    NOT NULL,
    mrr             INTEGER NOT NULL DEFAULT 0,
    -- For paid plans, start_date = date of the upgraded_plan event (not signup).
    -- For free plans, start_date = signup_date.
    start_date      DATE    NOT NULL,
    -- NULL end_date = subscription still active.
    end_date        DATE,

    CONSTRAINT chk_plan CHECK (plan IN ('free', 'pro', 'enterprise')),
    CONSTRAINT chk_mrr  CHECK (mrr >= 0),
    CONSTRAINT chk_dates CHECK (end_date IS NULL OR end_date > start_date)
);


-- -----------------------------------------------------------------------------
-- 2. Indexes — base tables
-- -----------------------------------------------------------------------------

-- users
CREATE INDEX idx_users_signup_date          ON users (signup_date);
CREATE INDEX idx_users_acquisition_channel  ON users (acquisition_channel);

-- events: the three main access patterns are
--   (a) filter by user           → funnel, retention, churn
--   (b) filter by event_name     → funnel step counts
--   (c) filter by timestamp range → NSM trend, cohort windows
-- The composite index covers (a)+(b) for funnel CTEs; (c) benefits from (timestamp).
CREATE INDEX idx_events_user_id             ON events (user_id);
CREATE INDEX idx_events_event_name          ON events (event_name);
CREATE INDEX idx_events_timestamp           ON events (event_timestamp);
CREATE INDEX idx_events_user_event_ts       ON events (user_id, event_name, event_timestamp);

-- subscriptions
CREATE INDEX idx_subs_user_id   ON subscriptions (user_id);
CREATE INDEX idx_subs_plan      ON subscriptions (plan);
CREATE INDEX idx_subs_dates     ON subscriptions (start_date, end_date);


-- -----------------------------------------------------------------------------
-- 3. Load data via COPY
-- -----------------------------------------------------------------------------
-- Run these commands from psql (not a SQL file) because \copy is a client-side
-- command that reads from your local filesystem.
--
-- Template (replace /absolute/path/to/data/):
--
--   \copy users         FROM '/path/to/data/users.csv'         CSV HEADER NULL AS '';
--   \copy events        FROM '/path/to/data/events.csv'        CSV HEADER;
--   \copy subscriptions FROM '/path/to/data/subscriptions.csv' CSV HEADER NULL AS '';
--
-- The NULL AS '' clause on users and subscriptions tells Postgres to treat
-- empty CSV cells as SQL NULL — which is how nulled acquisition_channel values
-- (injected at generation time) and blank end_date values are represented.
--
-- Alternatively, use Python + psycopg2:
--
--   import psycopg2, csv
--   conn = psycopg2.connect("dbname=saas_analytics user=postgres")
--   cur  = conn.cursor()
--   with open("data/users.csv") as f:
--       cur.copy_expert("COPY users FROM STDIN WITH CSV HEADER NULL AS ''", f)
--   conn.commit()
--
-- After loading, verify row counts:
--
--   SELECT 'users'         AS tbl, COUNT(*) FROM users
--   UNION ALL
--   SELECT 'events',                COUNT(*) FROM events
--   UNION ALL
--   SELECT 'subscriptions',         COUNT(*) FROM subscriptions;
--
-- Expected: users ~8,000 | events ~60,269 | subscriptions ~8,000
-- -----------------------------------------------------------------------------

COPY users FROM 'C:/Users/Test/Downloads/SQL Proj/data/users.csv' CSV HEADER NULL AS '';
COPY events FROM 'C:/Users/Test/Downloads/SQL Proj/data/events.csv' CSV HEADER;
COPY subscriptions FROM 'C:/Users/Test/Downloads/SQL Proj/data/subscriptions.csv' CSV HEADER NULL AS '';


TRUNCATE TABLE subscriptions, events, users RESTART IDENTITY CASCADE;

ALTER TABLE subscriptions DROP CONSTRAINT chk_dates;

COPY subscriptions FROM 'C:/Users/Test/Downloads/SQL Proj/data/subscriptions.csv' CSV HEADER NULL AS '';


UPDATE subscriptions
SET end_date = start_date + 7
WHERE end_date < start_date;

ALTER TABLE subscriptions
ADD CONSTRAINT chk_dates CHECK (end_date IS NULL OR end_date > start_date);

SELECT * FROM subscriptions
WHERE end_date IS NOT NULL AND end_date <= start_date;

SELECT 'users' AS tbl, COUNT(*) FROM users
UNION ALL SELECT 'events',        COUNT(*) FROM events
UNION ALL SELECT 'subscriptions', COUNT(*) FROM subscriptions;

SELECT COUNT(*) FROM subscriptions
WHERE end_date IS NOT NULL AND end_date <= start_date;

UPDATE subscriptions
SET end_date = start_date + 7
WHERE end_date IS NOT NULL AND end_date <= start_date;

SELECT COUNT(*) FROM subscriptions
WHERE end_date IS NOT NULL AND end_date <= start_date;