# SaaS Product Analytics Pipeline

An end-to-end analytics engineering project simulating a real SaaS product analytics stack — from synthetic data generation through PostgreSQL analytical views to a Power BI dashboard. Built to demonstrate production-grade SQL engineering, not just querying.

---

## Project Structure

```
saas-product-analytics/
├── generate_data.py       # Synthetic data generator (Python + Faker)
├── sql/
│   ├── 01_schema.sql      # Table DDL, constraints, indexes
│   ├── 02_analytics.sql   # All views and materialized views
│   └── 03_refresh.sql     # CONCURRENTLY refresh script
├── data/                  # Generated CSVs (gitignored)
│   ├── users.csv
│   ├── events.csv
│   └── subscriptions.csv
|└── README.md
|└── Dashboard.pbix (Power-BI file) 
```

---

## Stack

| Layer | Technology |
|---|---|
| Data Generation | Python 3, Faker, pandas |
| Database | PostgreSQL 16 |
| Dashboard | Power BI Desktop |

---

## Dataset

Synthetic SaaS event log simulating 8,000 users and ~60,000 events over 12 months. Generated with a fixed seed for reproducibility.

**Tables:**
- `users` — user_id, signup_date, acquisition_channel (3% NULL), country
- `events` — signed_up, completed_onboarding, activated_core_feature, invited_teammate, upgraded_plan, login (~60K rows)
- `subscriptions` — plan (free/pro/enterprise), MRR, start_date, end_date

**Deliberate messiness injected for realism:**
- 3% of users have NULL `acquisition_channel` (UTM tracking gaps)
- 1.5% of login events are near-duplicates (mobile SDK double-fire)
- 0.5% of login events have late-arrival timestamps (offline batching)

Reproduce the dataset:
```bash
python generate_data.py --num-users 8000 --seed 42 --out-dir ./data --sim-end 2026-07-25
```

---

## Schema Design

Three normalized tables with 9 indexes covering the primary access patterns — user lookups, event name filtering, and timestamp range scans. Constraints enforce data integrity (`chk_plan`, `chk_event_name`, `chk_dates`).

---

## Analytical Layer (PostgreSQL)

All analytical logic lives in SQL, not in Power BI DAX. Power BI reads only from pre-aggregated views.

### Cleaning View (plain view)
**`vw_clean_events`** — deduplicates near-duplicate login events using a 5-minute epoch bucket, and filters late-arrival events timestamped past the simulation window.

### Materialized Views
Materialized for query performance — Power BI reads pre-aggregated results instead of hitting raw events.

| View | What it computes | Key SQL techniques |
|---|---|---|
| `vw_funnel_steps` | 4-step funnel drop-off by acquisition channel | Conditional aggregation, UNION ALL unpivot, window functions (LAG, FIRST_VALUE) |
| `vw_cohort_retention` | Monthly cohort retention matrix (months 0–11) | DATE_TRUNC, DISTINCT pre-aggregation, exact month arithmetic |
| `vw_feature_adoption` | Activation vs retention/upgrade correlation by channel | Multi-condition CASE aggregation, rolling window activity flags |
| `vw_nsm_trend` | Monthly Activated MAU + MRR trend with MoM growth | LAG window function, LEFT JOIN subscription date range |

Each materialized view has a `UNIQUE INDEX` enabling `REFRESH MATERIALIZED VIEW CONCURRENTLY` — views stay queryable during refresh with no blocking. Total refresh time: ~450ms across all 4 views.

### Plain View
**`vw_churn_risk`** — per-user churn risk score (0–100) computed from three components:
- **Recency score** (0–40): days since last login
- **Frequency score** (0–30): login rate decay over last 30 vs prior 30 days
- **Adoption score** (0–30): whether the user ever activated the core feature

Outputs `churn_risk_tier` (High / Medium / Low) and `mrr_at_risk` for paid users. Not materialized because it uses `CURRENT_DATE` — scores must be live.

---

## Key Findings

**Funnel:**
- Only 12% of signups ever upgrade to a paid plan
- Largest drop-off at onboarding: referral channel converts 83% vs paid_ads at 51%
- Biggest channel insight: paid_ads brings the most volume but worst onboarding conversion

**Retention:**
- Average Month-1 retention: ~60%
- Average Month-3 retention: ~18%
- Classic SaaS decay curve consistent across all 13 cohorts

**Feature Adoption (the north star insight):**
- Users who activate the core feature have **41% 90-day retention vs 26%** for non-activated users
- Activated users average **9.7 logins vs 4.3** and **61 vs 23 active days**
- **33% of activated users upgrade** vs 0% of non-activated users
- Activation is the single strongest predictor of retention and revenue

**Churn Risk:**
- 3,417 High-risk free users represent a **$99K re-engagement revenue opportunity** if 1 in 30 converts to Pro
- Active paid users are predominantly Low-risk, confirming activation → paid conversion → retention flywheel

---

## Dashboard (Power BI)

Four pages, each reading from a dedicated materialized view:

| Page | View | Story |
|---|---|---|
| Executive Summary | `vw_nsm_trend` | NSM growth 30 → 776 activated MAU over 12 months |
| Funnel Analysis | `vw_funnel_steps` | Drop-off by step and channel |
| Retention Cohorts | `vw_cohort_retention` | Heatmap + decay curves across 13 cohorts |
| Feature Adoption & Churn Risk | `vw_feature_adoption` + `vw_churn_risk` | Activation signal + at-risk user segmentation |

---

## How to Run

**1. Generate data**
```bash
pip install faker pandas
python generate_data.py --num-users 8000 --seed 42 --out-dir ./data --sim-end 2026-07-25
```

**2. Set up PostgreSQL**
```sql
CREATE DATABASE saas_analytics;
```

**3. Create schema**

Run `sql/01_schema.sql` in pgAdmin Query Tool on `saas_analytics`.

**4. Load data**
```sql
COPY users         FROM '/path/to/data/users.csv'         CSV HEADER NULL AS '';
COPY events        FROM '/path/to/data/events.csv'        CSV HEADER;
COPY subscriptions FROM '/path/to/data/subscriptions.csv' CSV HEADER NULL AS '';
```

**5. Create views**

Run `sql/02_analytics.sql`.

**6. Refresh materialized views**

Run `sql/03_refresh.sql`.

**7. Connect Power BI**

Get Data → PostgreSQL → `localhost` / `saas_analytics` → select the 5 `vw_*_pbi` views → Load.

---

## Design Decisions

**Why materialized views instead of dbt?** This project intentionally avoids dbt to show that production-grade analytical layering is achievable in pure SQL. The same patterns (staging → intermediate → mart) apply — just implemented directly in Postgres.

**Why synthetic data?** No public SaaS event-log dataset exists at the right granularity. Generating it gives full control over schema, messiness injection, and causal signal (activation → retention) — and demonstrates that understanding what realistic data looks like is itself an analytical skill.

**Why Power BI over Streamlit?** This is an analytics-impact project, not a web app. Power BI's stakeholder-facing visual storytelling is on-genre for the use case. The heavy analytical work stays in SQL where it belongs.

## Dashboard and Database Snippets


- <img width="788" height="536" alt="image" src="https://github.com/user-attachments/assets/a24f00e7-f6f6-408e-a2fe-75eb848d4009" />



- <img width="793" height="776" alt="image" src="https://github.com/user-attachments/assets/3ee5f84a-68e9-4ae2-9a31-ef6e70277d6e" />



- <img width="1870" height="785" alt="image" src="https://github.com/user-attachments/assets/3ecd5ecf-6c90-4b39-93e9-4ec72264d315" />



- <img width="1870" height="788" alt="image" src="https://github.com/user-attachments/assets/0b9ae1bb-c9ce-4373-9f3a-efad3e547596" />



- <img width="1867" height="779" alt="image" src="https://github.com/user-attachments/assets/fb7d8dac-dcfc-49f2-8361-18bc840f8e80" />

## Insights 

- Funnel Analysis

Only 12% of signups ever convert to a paid plan — the funnel leaks heavily at every stage
Biggest single drop-off is at onboarding: 37% of users who sign up never complete it
Referral is the highest quality channel — 83% onboarding conversion vs paid_ads at 51%, and 46% upgrade rate vs paid_ads at 28%
Paid ads brings the most volume (1,937 signups) but the worst quality — lowest onboarding and upgrade rates of all channels
Implication: Reallocate budget from paid_ads toward referral incentive programs

- Retention Cohorts

Average Month-1 retention is 60% — 4 in 10 users who signed up don't come back after their first month
By Month-3 retention drops to 18% — the product loses 70% of its users within the first quarter
By Month-6 only 5% remain active — classic SaaS early churn problem
All 13 cohorts follow the same decay curve — the problem is structural, not seasonal
Implication: The product has an activation and habit-formation problem, not an acquisition problem

- Feature Adoption

Users who activate the core feature have 41% 90-day retention vs 26% for non-activated users — a 60% lift
Activated users average 9.7 logins vs 4.3 — more than double the engagement depth
Activated users stay active for 61 days on average vs 23 days — nearly 3x longer
33% of activated users upgrade to paid vs 0% of non-activated users
Feature activation is the single strongest predictor of retention, engagement, and revenue
Implication: The entire onboarding flow should be redesigned around getting users to activate the core feature as fast as possible — this is the "aha moment"

- Churn Risk & North Star Metric

NSM (Monthly Activated MAU) grew from 30 in July 2025 to a peak of 776 — 25x growth in 12 months
MoM growth slowed from +700% early stage to ~3% at maturity — expected S-curve, product is approaching saturation with current acquisition rates
3,417 High-risk free users who never activated represent a $99K revenue opportunity if 1 in 30 converts to Pro via a targeted re-engagement campaign
Active paid users are overwhelmingly Low-risk — confirming the activation → paid → retained flywheel works once users get there
Implication: Growth lever is no longer acquisition — it's converting the existing high-risk free user pool through activation nudges

