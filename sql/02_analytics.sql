-- =============================================================================
-- SaaS Product Analytics — Views & Materialized Views
-- 02_analytics.sql
-- =============================================================================
-- Run after 01_schema.sql + data load.
-- Dependency order:
--   vw_clean_events  (plain view — dedup + late-filter)
--       └── vw_funnel_steps          (materialized)
--       └── vw_cohort_retention      (materialized)
--       └── vw_feature_adoption      (materialized)
--       └── vw_nsm_trend             (materialized)
--       └── vw_churn_risk            (plain view — uses CURRENT_DATE, can't be cached)
-- =============================================================================


-- =============================================================================
-- LAYER 0 — Cleaning view
-- =============================================================================
-- vw_clean_events: single source of truth for all downstream views.
-- Applies two cleaning rules matching the known injected messiness:
--
--   Rule 1 — Deduplication (Messiness B):
--     Near-duplicate login events (same user, same event, fired within 5 min)
--     are collapsed to one row, keeping the earliest event_id.
--     Bucket strategy: floor(epoch_seconds / 300) gives a 5-minute window.
--     Note: events at the boundary of two adjacent buckets may survive as a pair
--     in a small number of cases — acceptable in practice; a production pipeline
--     would run a more expensive lag-based dedup.
--
--   Rule 2 — Late-event filter (Messiness C):
--     Events timestamped past CURRENT_DATE are pipeline anomalies (offline/mobile
--     batching sending stale events). Excluded here; document this in your writeup.
--
-- This is a plain VIEW (not materialized) because it is cheap and must stay
-- in sync with the base events table without a manual REFRESH step.
-- =============================================================================

DROP VIEW IF EXISTS vw_clean_events CASCADE;

CREATE OR REPLACE VIEW vw_clean_events AS
WITH deduped AS (
    SELECT
        event_id,
        user_id,
        event_name,
        event_timestamp,
        -- 5-minute bucket deduplication key
        ROW_NUMBER() OVER (
            PARTITION BY
                user_id,
                event_name,
                (EXTRACT(EPOCH FROM event_timestamp)::BIGINT / 300)  -- 5-min bucket
            ORDER BY event_id   -- keep the earliest event_id in the bucket
        ) AS rn
    FROM events
)
SELECT
    event_id,
    user_id,
    event_name,
    event_timestamp
FROM deduped
WHERE
    rn = 1
    -- Rule 2: drop events timestamped past today (late-arrival anomalies)
    AND event_timestamp <= CURRENT_TIMESTAMP;


-- =============================================================================
-- LAYER 1 — Materialized Views
-- =============================================================================
-- Each view is materialized because it involves expensive aggregations over the
-- full event history (self-joins, window functions, GROUP BY over 60K+ rows).
-- Power BI reads from these pre-aggregated views — never from raw events.
--
-- CONCURRENTLY refresh requires a UNIQUE INDEX on each materialized view.
-- Unique indexes are created immediately after each view definition.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- vw_funnel_steps — Funnel drop-off analysis, sliceable by channel
-- -----------------------------------------------------------------------------
-- Answers: at which step do users drop off? Does the channel affect conversion?
-- Shape: one row per (acquisition_channel × funnel_step).
-- Power BI use: Funnel chart sliced by channel; step_conversion_pct bar chart.
-- -----------------------------------------------------------------------------

DROP MATERIALIZED VIEW IF EXISTS vw_funnel_steps CASCADE;

CREATE MATERIALIZED VIEW vw_funnel_steps AS
WITH user_events AS (
    -- One row per user: flags for each funnel step they completed
    SELECT
        u.user_id,
        -- Null channels are grouped as 'unknown' for clean Power BI slicing
        COALESCE(u.acquisition_channel, 'unknown') AS acquisition_channel,
        MAX(CASE WHEN e.event_name = 'signed_up'              THEN 1 ELSE 0 END) AS did_signup,
        MAX(CASE WHEN e.event_name = 'completed_onboarding'   THEN 1 ELSE 0 END) AS did_onboard,
        MAX(CASE WHEN e.event_name = 'activated_core_feature' THEN 1 ELSE 0 END) AS did_activate,
        MAX(CASE WHEN e.event_name = 'invited_teammate'       THEN 1 ELSE 0 END) AS did_invite,
        MAX(CASE WHEN e.event_name = 'upgraded_plan'          THEN 1 ELSE 0 END) AS did_upgrade
    FROM users u
    LEFT JOIN vw_clean_events e ON u.user_id = e.user_id
    GROUP BY u.user_id, u.acquisition_channel
),
channel_funnel AS (
    -- Aggregate to (channel × step) counts.
    -- invited_teammate is intentionally NOT a funnel step: 74% of upgrades
    -- happen without a prior invite event. Inviting is a parallel virality
    -- behaviour, not a prerequisite for conversion. Treat it as a product
    -- metric in vw_feature_adoption, not a conversion gate here.
    SELECT
        acquisition_channel,
        SUM(did_signup)   AS signups,
        SUM(did_onboard)  AS onboardings,
        SUM(did_activate) AS activations,
        SUM(did_upgrade)  AS upgrades,
        -- Kept for reference / Power BI tooltip, but not in the funnel sequence
        SUM(did_invite)   AS viral_invites
    FROM user_events
    GROUP BY acquisition_channel
),
unpivoted AS (
    -- Unpivot: 4-step linear funnel (all step conversions will be ≤ 100%)
    SELECT acquisition_channel, 1 AS step_order, 'signed_up'              AS step_name, signups     AS user_count FROM channel_funnel
    UNION ALL
    SELECT acquisition_channel, 2,               'completed_onboarding',                onboardings               FROM channel_funnel
    UNION ALL
    SELECT acquisition_channel, 3,               'activated_core_feature',              activations               FROM channel_funnel
    UNION ALL
    SELECT acquisition_channel, 4,               'upgraded_plan',                       upgrades                  FROM channel_funnel
)
SELECT
    f.acquisition_channel,
    u.step_order,
    u.step_name,
    u.user_count,
    -- Step-over-step conversion (NULL at step 1 — no previous step).
    -- All values will be ≤ 100% with the corrected 4-step funnel.
    ROUND(
        100.0 * u.user_count
        / NULLIF(LAG(u.user_count) OVER (PARTITION BY u.acquisition_channel ORDER BY u.step_order), 0),
        2
    ) AS step_conversion_pct,
    -- Conversion relative to top-of-funnel (signed_up = 100%)
    ROUND(
        100.0 * u.user_count
        / NULLIF(FIRST_VALUE(u.user_count) OVER (PARTITION BY u.acquisition_channel ORDER BY u.step_order), 0),
        2
    ) AS pct_of_signups,
    -- Virality metric: users from this channel who invited a teammate.
    -- Not a funnel gate, but useful for a Power BI tooltip on the upgrade step.
    f.viral_invites
FROM unpivoted u
JOIN channel_funnel f USING (acquisition_channel)
ORDER BY u.acquisition_channel, u.step_order;

-- Unique index required for REFRESH MATERIALIZED VIEW CONCURRENTLY
CREATE UNIQUE INDEX uidx_funnel_channel_step
    ON vw_funnel_steps (acquisition_channel, step_order);


-- -----------------------------------------------------------------------------
-- vw_cohort_retention — Monthly cohort retention matrix
-- -----------------------------------------------------------------------------
-- Answers: what % of users from cohort month M were still logging in N months later?
-- Shape: one row per (cohort_month × months_since_signup), months 0-11.
-- Power BI use: matrix/heatmap visual; standard cohort triangle.
--
-- Design note: we pre-aggregate to a user_activity_month grain first (DISTINCT)
-- before joining to cohorts. Doing this aggregation directly against raw events
-- in the final GROUP BY is 3-5x slower at this data volume.
-- -----------------------------------------------------------------------------

DROP MATERIALIZED VIEW IF EXISTS vw_cohort_retention CASCADE;

CREATE MATERIALIZED VIEW vw_cohort_retention AS
WITH cohort_base AS (
    SELECT
        user_id,
        DATE_TRUNC('month', signup_date)::DATE AS cohort_month
    FROM users
),
monthly_active AS (
    -- One row per (user, month) where the user had at least one login
    SELECT DISTINCT
        user_id,
        DATE_TRUNC('month', event_timestamp)::DATE AS activity_month
    FROM vw_clean_events
    WHERE event_name = 'login'
),
cohort_sizes AS (
    SELECT cohort_month, COUNT(*) AS cohort_size
    FROM cohort_base
    GROUP BY cohort_month
),
retention_grid AS (
    SELECT
        cb.cohort_month,
        cs.cohort_size,
        -- Exact month offset: avoids floating-point issues with epoch arithmetic
        (
            (DATE_PART('year',  ma.activity_month)::INT - DATE_PART('year',  cb.cohort_month)::INT) * 12 +
            (DATE_PART('month', ma.activity_month)::INT - DATE_PART('month', cb.cohort_month)::INT)
        ) AS months_since_signup,
        COUNT(DISTINCT cb.user_id) AS retained_users
    FROM cohort_base cb
    JOIN cohort_sizes cs ON cb.cohort_month = cs.cohort_month
    JOIN monthly_active ma ON cb.user_id = ma.user_id
    -- Only count activity in the same month or later (no negative offsets)
    WHERE ma.activity_month >= cb.cohort_month
    GROUP BY cb.cohort_month, cs.cohort_size, months_since_signup
)
SELECT
    cohort_month,
    cohort_size,
    months_since_signup,
    retained_users,
    ROUND(100.0 * retained_users / cohort_size, 2) AS retention_pct
FROM retention_grid
-- Cap at 11 months: cohorts < 12 months old don't have all cells, which is
-- expected (the triangle shape) — Power BI handles nulls gracefully here.
WHERE months_since_signup BETWEEN 0 AND 11
ORDER BY cohort_month, months_since_signup;

CREATE UNIQUE INDEX uidx_cohort_month_offset
    ON vw_cohort_retention (cohort_month, months_since_signup);


-- -----------------------------------------------------------------------------
-- vw_feature_adoption — Feature adoption vs retention & upgrade correlation
-- -----------------------------------------------------------------------------
-- Answers: do users who activate the core feature retain longer and upgrade more?
--          Does the answer vary by acquisition channel?
-- Shape: one row per (did_activate × acquisition_channel).
-- Power BI use: grouped bar chart (activated vs not) for each metric.
--
-- Key metrics:
--   avg_active_span_days   — time between first and last login
--   pct_active_last_90d    — proxy for 90-day retention
--   pct_upgraded           — upgrade rate
--   avg_total_logins       — engagement depth
--
-- This is the "north star insight" view: the activation → retention correlation
-- is the causal signal baked into the data generator (0.92 vs 0.78 weekly
-- survival), so this view should show a clear lift. Cite specific numbers in
-- your resume bullet and project writeup.
-- -----------------------------------------------------------------------------

DROP MATERIALIZED VIEW IF EXISTS vw_feature_adoption CASCADE;

CREATE MATERIALIZED VIEW vw_feature_adoption AS
WITH user_flags AS (
    SELECT
        u.user_id,
        COALESCE(u.acquisition_channel, 'unknown') AS acquisition_channel,
        MAX(CASE WHEN e.event_name = 'activated_core_feature' THEN 1 ELSE 0 END) AS did_activate,
        MAX(CASE WHEN e.event_name = 'upgraded_plan'          THEN 1 ELSE 0 END) AS did_upgrade,
        MAX(CASE WHEN e.event_name = 'invited_teammate'       THEN 1 ELSE 0 END) AS did_invite
    FROM users u
    LEFT JOIN vw_clean_events e ON u.user_id = e.user_id
    GROUP BY u.user_id, u.acquisition_channel
),
login_stats AS (
    SELECT
        user_id,
        COUNT(*)                      AS total_logins,
        MIN(event_timestamp)::DATE    AS first_login_date,
        MAX(event_timestamp)::DATE    AS last_login_date,
        -- Active span: days between first and last login (0 for single-session users)
        (MAX(event_timestamp)::DATE - MIN(event_timestamp)::DATE) AS active_span_days,
        -- 90-day retention flag: had a login in the last 90 days
        MAX(CASE WHEN event_timestamp >= CURRENT_DATE - INTERVAL '90 days' THEN 1 ELSE 0 END) AS active_last_90d,
        -- 30-day retention flag
        MAX(CASE WHEN event_timestamp >= CURRENT_DATE - INTERVAL '30 days' THEN 1 ELSE 0 END) AS active_last_30d
    FROM vw_clean_events
    WHERE event_name = 'login'
    GROUP BY user_id
)
SELECT
    uf.did_activate,
    uf.acquisition_channel,
    COUNT(*)                                                    AS user_count,
    ROUND(AVG(ls.total_logins),       2)                       AS avg_total_logins,
    ROUND(AVG(ls.active_span_days),   1)                       AS avg_active_span_days,
    ROUND(100.0 * SUM(ls.active_last_30d) / COUNT(*), 2)      AS pct_active_last_30d,
    ROUND(100.0 * SUM(ls.active_last_90d) / COUNT(*), 2)      AS pct_active_last_90d,
    ROUND(100.0 * SUM(uf.did_upgrade)     / COUNT(*), 2)      AS pct_upgraded,
    ROUND(100.0 * SUM(uf.did_invite)      / COUNT(*), 2)      AS pct_invited_teammate
FROM user_flags uf
LEFT JOIN login_stats ls ON uf.user_id = ls.user_id
GROUP BY uf.did_activate, uf.acquisition_channel
ORDER BY uf.did_activate DESC, uf.acquisition_channel;

CREATE UNIQUE INDEX uidx_adoption_activate_channel
    ON vw_feature_adoption (did_activate, acquisition_channel);


-- -----------------------------------------------------------------------------
-- vw_nsm_trend — North Star Metric monthly trend
-- -----------------------------------------------------------------------------
-- North Star Metric definition:
--   "Monthly Activated Users" (MAU-A) — users who (a) have ever activated
--   the core feature AND (b) logged in at least once during the month.
--
-- Rationale: raw MAU rewards sign-ups; MAU-A rewards product value delivery.
--   A rising MAU with flat MAU-A means acquisition is working but retention
--   and onboarding are broken — exactly the story this dataset can show.
--
-- Additional columns:
--   mau              — all users who logged in that month (raw MAU for comparison)
--   monthly_mrr      — MRR from subscriptions active during that month
--   activated_pct    — MAU-A / MAU: quality-of-engagement ratio
--   mom_growth_pct   — month-over-month growth in MAU-A
--
-- Power BI use: line chart (MAU vs MAU-A over time); MoM growth % card/line.
-- Light DAX overlay for rolling 3-month average is the right Power BI touch here.
-- -----------------------------------------------------------------------------

DROP MATERIALIZED VIEW IF EXISTS vw_nsm_trend CASCADE;

CREATE MATERIALIZED VIEW vw_nsm_trend AS
WITH activated_ever AS (
    -- Users who have hit activated_core_feature at any point
    SELECT DISTINCT user_id
    FROM vw_clean_events
    WHERE event_name = 'activated_core_feature'
),
monthly_logins AS (
    SELECT
        user_id,
        DATE_TRUNC('month', event_timestamp)::DATE AS activity_month
    FROM vw_clean_events
    WHERE event_name = 'login'
    GROUP BY user_id, DATE_TRUNC('month', event_timestamp)::DATE
),
monthly_mrr AS (
    -- MRR from subscriptions active at any point during each month.
    -- Uses the first day of the month as the probe date.
    -- A subscription is "active during month M" if:
    --   start_date <= first_day_of_M  AND  (end_date IS NULL OR end_date >= first_day_of_M)
    SELECT
        ml.activity_month,
        SUM(s.mrr) AS mrr_from_active_subs
    FROM monthly_logins ml
    JOIN subscriptions s ON ml.user_id = s.user_id
    WHERE
        s.plan != 'free'
        AND s.start_date  <= ml.activity_month
        AND (s.end_date IS NULL OR s.end_date >= ml.activity_month)
    GROUP BY ml.activity_month
),
monthly_agg AS (
    SELECT
        ml.activity_month,
        COUNT(DISTINCT ml.user_id)                                                      AS mau,
        COUNT(DISTINCT CASE WHEN ae.user_id IS NOT NULL THEN ml.user_id END)            AS activated_mau,
        COALESCE(mr.mrr_from_active_subs, 0)                                            AS monthly_mrr
    FROM monthly_logins ml
    LEFT JOIN activated_ever ae ON ml.user_id = ae.user_id
    LEFT JOIN monthly_mrr    mr ON ml.activity_month = mr.activity_month
    GROUP BY ml.activity_month, mr.mrr_from_active_subs
)
SELECT
    activity_month,
    mau,
    activated_mau,
    monthly_mrr,
    ROUND(100.0 * activated_mau / NULLIF(mau, 0), 2)   AS activated_pct,
    -- MoM growth on the NSM (MAU-A)
    LAG(activated_mau) OVER (ORDER BY activity_month)   AS prev_month_activated_mau,
    ROUND(
        100.0 * (activated_mau - LAG(activated_mau) OVER (ORDER BY activity_month))
        / NULLIF(LAG(activated_mau) OVER (ORDER BY activity_month), 0),
        2
    )                                                    AS mom_growth_pct
FROM monthly_agg
ORDER BY activity_month;

-- NSM trend is small enough that the unique index is trivial cost
CREATE UNIQUE INDEX uidx_nsm_activity_month
    ON vw_nsm_trend (activity_month);


-- =============================================================================
-- LAYER 2 — Plain Views (not materialized)
-- =============================================================================


-- -----------------------------------------------------------------------------
-- vw_churn_risk — Per-user churn risk score
-- -----------------------------------------------------------------------------
-- Why NOT materialized: this view uses CURRENT_DATE for recency calculations.
-- Materializing it would freeze the recency scores at refresh time — wrong.
-- Power BI's DirectQuery mode will re-execute this view on each report load,
-- which is correct for a "today's risk" view.
-- (If report load time becomes an issue, schedule a nightly CRON to write
-- results to a physical churn_risk_scores table instead.)
--
-- Scoring model (SQL-only heuristic, max 100 points):
--   Recency score  (0-40): how long since the user last logged in
--   Frequency score(0-30): has their login rate decayed in the last 30 days?
--   Adoption score (0-30): did they ever activate the core feature?
--
-- Risk tiers:
--   High   >= 60  (at risk of churning soon)
--   Medium >= 30  (declining engagement)
--   Low     < 30  (healthy)
--
-- mrr_at_risk: $MRR of High-tier paid users — the headline "impact" number
-- for your resume bullet and the Power BI executive summary page.
-- -----------------------------------------------------------------------------

DROP VIEW IF EXISTS vw_churn_risk;

CREATE OR REPLACE VIEW vw_churn_risk AS
WITH last_login AS (
    SELECT
        user_id,
        MAX(event_timestamp)::DATE AS last_login_date,
        (CURRENT_DATE - MAX(event_timestamp)::DATE) AS days_since_login
    FROM vw_clean_events
    WHERE event_name = 'login'
    GROUP BY user_id
),
login_windows AS (
    -- Login counts in the current 30-day window vs the prior 30-day window
    -- Used to detect frequency decay (the earliest churn signal)
    SELECT
        user_id,
        COUNT(CASE WHEN event_timestamp >= CURRENT_DATE - INTERVAL '30 days'
                    THEN 1 END)                                              AS logins_last_30d,
        COUNT(CASE WHEN event_timestamp  < CURRENT_DATE - INTERVAL '30 days'
                    AND  event_timestamp >= CURRENT_DATE - INTERVAL '60 days'
                    THEN 1 END)                                              AS logins_prev_30d
    FROM vw_clean_events
    WHERE event_name = 'login'
    GROUP BY user_id
),
user_features AS (
    SELECT
        user_id,
        MAX(CASE WHEN event_name = 'activated_core_feature' THEN 1 ELSE 0 END) AS is_activated
    FROM vw_clean_events
    GROUP BY user_id
),
scored AS (
    SELECT
        u.user_id,
        COALESCE(u.acquisition_channel, 'unknown') AS acquisition_channel,
        u.country,
        s.plan,
        s.mrr,
        ll.last_login_date,
        ll.days_since_login,
        lw.logins_last_30d,
        lw.logins_prev_30d,
        uf.is_activated,

        -- Component scores (capped individually to prevent double-overflow)
        CASE
            WHEN ll.days_since_login > 60 THEN 40
            WHEN ll.days_since_login > 30 THEN 25
            WHEN ll.days_since_login > 14 THEN 15
            ELSE 0
        END AS recency_score,

        CASE
            WHEN lw.logins_prev_30d > 0 AND lw.logins_last_30d = 0 THEN 30
            WHEN lw.logins_prev_30d > lw.logins_last_30d * 2       THEN 20
            WHEN lw.logins_prev_30d > lw.logins_last_30d            THEN 10
            ELSE 0
        END AS frequency_score,

        CASE WHEN uf.is_activated = 0 THEN 30 ELSE 0 END AS adoption_score

    FROM users u
    JOIN subscriptions s         ON u.user_id = s.user_id
    LEFT JOIN last_login ll      ON u.user_id = ll.user_id
    LEFT JOIN login_windows lw   ON u.user_id = lw.user_id
    LEFT JOIN user_features uf   ON u.user_id = uf.user_id
    -- View is scoped to active subscriptions (end_date IS NULL)
    -- Free users are included: they can churn to a competitor even without billing
    WHERE s.end_date IS NULL
)
SELECT
    user_id,
    acquisition_channel,
    country,
    plan,
    mrr,
    last_login_date,
    days_since_login,
    logins_last_30d,
    logins_prev_30d,
    is_activated,
    recency_score,
    frequency_score,
    adoption_score,

    -- Total risk score (floor 0, ceiling 100)
    LEAST(recency_score + frequency_score + adoption_score, 100) AS churn_risk_score,

    CASE
        WHEN LEAST(recency_score + frequency_score + adoption_score, 100) >= 60 THEN 'High'
        WHEN LEAST(recency_score + frequency_score + adoption_score, 100) >= 30 THEN 'Medium'
        ELSE 'Low'
    END AS churn_risk_tier,

    -- Revenue at risk: MRR of Medium-or-High-tier paid users.
    -- High-risk active paid users are rare (most churned ones already have end_date set),
    -- so Medium (score ≥ 30) is the meaningful early-warning threshold for retention action.
    -- This value populates the "MRR at risk" card on the Power BI executive summary page.
    CASE
        WHEN LEAST(recency_score + frequency_score + adoption_score, 100) >= 30
             AND plan != 'free' THEN mrr
        ELSE 0
    END AS mrr_at_risk,

    -- Revenue opportunity: Pro MRR that WOULD be gained if each High-risk free
    -- user converted to Pro. Used for the "re-engagement opportunity" metric.
    -- (Power BI: multiply by your estimated re-engagement conversion rate.)
    CASE
        WHEN LEAST(recency_score + frequency_score + adoption_score, 100) >= 60
             AND plan = 'free' THEN 29   -- Pro plan MRR
        ELSE 0
    END AS revenue_opportunity_if_converted

FROM scored;
