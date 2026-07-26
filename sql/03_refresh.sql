-- =============================================================================
-- SaaS Product Analytics — Materialized View Refresh
-- 03_refresh.sql
-- =============================================================================
-- Run this script whenever the base events / subscriptions data is updated
-- (e.g., after appending a new batch of synthetic events to simulate "today").
--
-- CONCURRENTLY explained:
--   Without CONCURRENTLY, a refresh takes an exclusive lock on the view —
--   any Power BI query running at the same time will block until refresh
--   completes. With CONCURRENTLY, Postgres builds the new version in the
--   background and swaps atomically, so the view stays queryable throughout.
--
-- Requirement for CONCURRENTLY:
--   Each materialized view must have a UNIQUE INDEX. These are created in
--   02_analytics.sql. If you drop and recreate a view, recreate its index too
--   before running this script, or the CONCURRENTLY keyword will error.
--
-- Run order matters:
--   vw_funnel_steps, vw_cohort_retention, and vw_feature_adoption all
--   depend on vw_clean_events (a plain view — no refresh needed).
--   vw_nsm_trend also depends on subscriptions directly, so refresh it last.
--
-- Execution time (expected at 8K users / 60K events):
--   Each view: 1-4 seconds on a local Postgres instance.
--   Total: ~10 seconds. At scale (1M+ events), add a partial index on
--   events(event_timestamp) for the most recent 90 days.
-- =============================================================================

-- Step 1: Funnel (reads vw_clean_events + users)
REFRESH MATERIALIZED VIEW CONCURRENTLY vw_funnel_steps;

-- Step 2: Cohort retention (reads vw_clean_events + users)
REFRESH MATERIALIZED VIEW CONCURRENTLY vw_cohort_retention;

-- Step 3: Feature adoption (reads vw_clean_events + users)
REFRESH MATERIALIZED VIEW CONCURRENTLY vw_feature_adoption;

-- Step 4: NSM trend (reads vw_clean_events + subscriptions — refresh last)
REFRESH MATERIALIZED VIEW CONCURRENTLY vw_nsm_trend;

-- vw_churn_risk is a plain view — no refresh needed.
-- It re-executes against vw_clean_events on every Power BI query.

-- =============================================================================
-- Optional: log refresh times (useful to include in your project writeup)
-- =============================================================================
-- Run this before/after the REFRESHes to measure wall-clock time:
--
--   \timing on
--   REFRESH MATERIALIZED VIEW CONCURRENTLY vw_cohort_retention;
--   \timing off
--
-- Or wrap in a DO block for automated logging:
--
-- DO $$
-- DECLARE
--     t TIMESTAMPTZ;
-- BEGIN
--     t := clock_timestamp();
--     REFRESH MATERIALIZED VIEW CONCURRENTLY vw_funnel_steps;
--     RAISE NOTICE 'vw_funnel_steps refreshed in %', clock_timestamp() - t;
--
--     t := clock_timestamp();
--     REFRESH MATERIALIZED VIEW CONCURRENTLY vw_cohort_retention;
--     RAISE NOTICE 'vw_cohort_retention refreshed in %', clock_timestamp() - t;
--
--     t := clock_timestamp();
--     REFRESH MATERIALIZED VIEW CONCURRENTLY vw_feature_adoption;
--     RAISE NOTICE 'vw_feature_adoption refreshed in %', clock_timestamp() - t;
--
--     t := clock_timestamp();
--     REFRESH MATERIALIZED VIEW CONCURRENTLY vw_nsm_trend;
--     RAISE NOTICE 'vw_nsm_trend refreshed in %', clock_timestamp() - t;
-- END;
-- $$;
-- =============================================================================


SELECT 'vw_funnel_steps'     AS view_name, COUNT(*) FROM vw_funnel_steps
UNION ALL SELECT 'vw_cohort_retention',     COUNT(*) FROM vw_cohort_retention
UNION ALL SELECT 'vw_feature_adoption',     COUNT(*) FROM vw_feature_adoption
UNION ALL SELECT 'vw_nsm_trend',            COUNT(*) FROM vw_nsm_trend
UNION ALL SELECT 'vw_churn_risk',           COUNT(*) FROM vw_churn_risk;


CREATE OR REPLACE VIEW vw_funnel_steps_pbi      AS SELECT * FROM vw_funnel_steps;
CREATE OR REPLACE VIEW vw_cohort_retention_pbi   AS SELECT * FROM vw_cohort_retention;
CREATE OR REPLACE VIEW vw_feature_adoption_pbi   AS SELECT * FROM vw_feature_adoption;
CREATE OR REPLACE VIEW vw_nsm_trend_pbi          AS SELECT * FROM vw_nsm_trend;
