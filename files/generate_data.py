"""
SaaS Product Analytics — Synthetic Data Generator (v2 — patched)
=================================================================
Changes vs v1:
  FIX-1  Subscription start_date now uses the actual upgraded_plan event
         timestamp, not signup_date. This makes MRR-by-month charts correct.
  FIX-2  Deliberate messiness injected in a post-processing pass:
           • ~3 % of users have acquisition_channel nulled out
             (simulates CRM/UTM tracking gaps — common in real pipelines)
           • ~1.5 % of login events are duplicated as near-duplicates
             (same user, ±0–300 seconds offset — simulates double-fire
             from mobile SDK retry logic; must be deduped in SQL)
           • ~0.5 % of login events get a "late arrival" timestamp
             pushed 3–10 days forward (simulates batched offline events
             arriving late; creates ordering anomalies to clean in SQL)
         These are injected deterministically from the same seed so the
         dataset is reproducible. Document the injection rates in your
         writeup — they are a feature, not a flaw.

Output: three CSVs in --out-dir, ready to COPY into Postgres.

Usage:
    python3 generate_data.py --num-users 8000 --seed 42 --out-dir ./data
"""

import argparse
import csv
import os
import random
from datetime import datetime, timedelta

from faker import Faker

fake = Faker()

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

ACQUISITION_CHANNELS = {
    # channel: (share of signups, onboarding conv multiplier, upgrade conv multiplier)
    "organic_search": (0.30, 1.00, 1.00),
    "paid_ads":       (0.25, 0.80, 0.85),
    "referral":       (0.15, 1.25, 1.30),
    "content_social": (0.20, 0.95, 0.90),
    "direct":         (0.10, 1.05, 1.00),
}

COUNTRIES = [
    "India", "United States", "United Kingdom", "Germany",
    "Canada", "Australia", "Singapore", "Brazil", "Nigeria", "Netherlands",
]

PLAN_MRR = {"free": 0, "pro": 29, "enterprise": 149}

BASE_ONBOARD_RATE   = 0.65
BASE_ACTIVATE_RATE  = 0.55   # of onboarded
BASE_INVITE_RATE    = 0.25   # of activated
BASE_UPGRADE_RATE   = 0.35   # of activated

ENGAGED_WEEKLY_SURVIVAL   = 0.92   # if activated core feature
UNENGAGED_WEEKLY_SURVIVAL = 0.78   # if never activated

MAX_WEEKS_HISTORY = 52

# -- Messiness injection rates (post-processing pass) ----------------------
NULL_CHANNEL_RATE   = 0.03   # share of users whose channel is nulled
DUPE_LOGIN_RATE     = 0.015  # share of login events duplicated
LATE_EVENT_RATE     = 0.005  # share of login events given a late timestamp


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def daterange_days(start: datetime, end: datetime) -> int:
    return (end - start).days


def weighted_channel_choice() -> str:
    channels = list(ACQUISITION_CHANNELS.keys())
    weights  = [ACQUISITION_CHANNELS[c][0] for c in channels]
    return random.choices(channels, weights=weights, k=1)[0]


# ---------------------------------------------------------------------------
# Core generator
# ---------------------------------------------------------------------------

def generate(num_users: int, seed: int, out_dir: str, sim_end: datetime) -> None:
    random.seed(seed)
    Faker.seed(seed)

    sim_start = sim_end - timedelta(days=365)

    users_rows  = []
    events_rows = []
    subs_rows   = []

    event_id = 1
    sub_id   = 1

    for user_id in range(1, num_users + 1):
        channel = weighted_channel_choice()
        _, onboard_mult, upgrade_mult = ACQUISITION_CHANNELS[channel]

        signup_offset = random.randint(0, daterange_days(sim_start, sim_end) - 1)
        signup_date   = sim_start + timedelta(days=signup_offset)
        country       = random.choice(COUNTRIES)

        users_rows.append({
            "user_id":             user_id,
            "signup_date":         signup_date.date().isoformat(),
            "acquisition_channel": channel,
            "country":             country,
        })

        # ── Funnel events ────────────────────────────────────────────────
        events_rows.append({
            "event_id": event_id, "user_id": user_id,
            "event_name": "signed_up",
            "event_timestamp": signup_date.isoformat(),
        })
        event_id += 1

        onboarded = random.random() < min(BASE_ONBOARD_RATE * onboard_mult, 0.98)
        activated = False
        upgraded  = False

        # FIX-1: track the exact moment the upgrade event fires
        upgrade_ts: datetime | None = None

        if onboarded:
            ts = signup_date + timedelta(hours=random.randint(1, 72))
            events_rows.append({
                "event_id": event_id, "user_id": user_id,
                "event_name": "completed_onboarding",
                "event_timestamp": ts.isoformat(),
            })
            event_id += 1

            activated = random.random() < BASE_ACTIVATE_RATE
            if activated:
                ts2 = ts + timedelta(hours=random.randint(1, 96))
                events_rows.append({
                    "event_id": event_id, "user_id": user_id,
                    "event_name": "activated_core_feature",
                    "event_timestamp": ts2.isoformat(),
                })
                event_id += 1

                if random.random() < BASE_INVITE_RATE:
                    ts3 = ts2 + timedelta(days=random.randint(1, 14))
                    if ts3 <= sim_end:
                        events_rows.append({
                            "event_id": event_id, "user_id": user_id,
                            "event_name": "invited_teammate",
                            "event_timestamp": ts3.isoformat(),
                        })
                        event_id += 1

                upgraded = random.random() < min(BASE_UPGRADE_RATE * upgrade_mult, 0.95)
                if upgraded:
                    ts4 = ts2 + timedelta(days=random.randint(1, 21))
                    if ts4 <= sim_end:
                        events_rows.append({
                            "event_id": event_id, "user_id": user_id,
                            "event_name": "upgraded_plan",
                            "event_timestamp": ts4.isoformat(),
                        })
                        event_id += 1
                        upgrade_ts = ts4   # FIX-1: capture actual upgrade time

        # ── Weekly engagement / login simulation ─────────────────────────
        survival_p     = ENGAGED_WEEKLY_SURVIVAL if activated else UNENGAGED_WEEKLY_SURVIVAL
        weeks_available = min(MAX_WEEKS_HISTORY, daterange_days(signup_date, sim_end) // 7)

        last_active_week = 0
        for week in range(weeks_available):
            if random.random() < survival_p:
                login_ts = signup_date + timedelta(
                    days=week * 7 + random.randint(0, 6),
                    hours=random.randint(8, 22),
                )
                if login_ts <= sim_end:
                    events_rows.append({
                        "event_id": event_id, "user_id": user_id,
                        "event_name": "login",
                        "event_timestamp": login_ts.isoformat(),
                    })
                    event_id += 1
                    last_active_week = week
            else:
                break   # churned this week — stop generating logins

        # ── Subscription record ───────────────────────────────────────────
        if upgraded:
            plan = "enterprise" if random.random() < 0.25 else "pro"
        else:
            plan = "free"

        # FIX-1: use upgrade_ts as sub start for paid plans, not signup_date
        sub_start = upgrade_ts if (upgraded and upgrade_ts is not None) else signup_date

        churned_out = last_active_week < weeks_available - 1 and weeks_available > 3
        if churned_out and plan != "free":
            sub_end = signup_date + timedelta(weeks=last_active_week + 1)
            sub_end = min(sub_end, sim_end)
            # FIX-3: sub_end must be strictly after sub_start at the DATE level.
            # Two edge cases both require this check:
            #   (a) upgrade_ts > churn_date → sub_end < sub_start
            #   (b) same calendar day, different time → sub_end.date() == sub_start.date()
            # Compare dates (not datetimes) to catch both. If we can't fit a valid
            # window before sim_end, mark the subscription as still active (end = None).
            if sub_end.date() <= sub_start.date():
                buffered = sub_start + timedelta(days=7)
                sub_end = buffered if buffered.date() > sub_start.date() and buffered <= sim_end else None
        else:
            sub_end = None

        subs_rows.append({
            "subscription_id": sub_id,
            "user_id":         user_id,
            "plan":            plan,
            "mrr":             PLAN_MRR[plan],
            "start_date":      sub_start.date().isoformat(),
            "end_date":        sub_end.date().isoformat() if sub_end else "",
        })
        sub_id += 1

    # ── Post-processing: inject realistic data messiness ─────────────────
    # Seeded separately so injections are stable and reproducible.
    mess_rng = random.Random(seed + 999)

    # -- Messiness A: null acquisition_channel for ~3% of users -----------
    user_indices_to_null = mess_rng.sample(
        range(len(users_rows)),
        k=int(len(users_rows) * NULL_CHANNEL_RATE),
    )
    for idx in user_indices_to_null:
        users_rows[idx]["acquisition_channel"] = ""   # empty string → NULL via COPY

    # -- Messiness B: duplicate ~1.5% of login events (near-dupe) ---------
    login_event_indices = [
        i for i, e in enumerate(events_rows) if e["event_name"] == "login"
    ]
    dupe_indices = mess_rng.sample(
        login_event_indices,
        k=int(len(login_event_indices) * DUPE_LOGIN_RATE),
    )
    dupe_rows = []
    for idx in dupe_indices:
        original = events_rows[idx]
        # Parse and nudge timestamp by 0-300 seconds (same session, double-fire)
        orig_ts = datetime.fromisoformat(original["event_timestamp"])
        nudge   = timedelta(seconds=mess_rng.randint(0, 300))
        dupe_rows.append({
            "event_id":        event_id,
            "user_id":         original["user_id"],
            "event_name":      "login",
            "event_timestamp": (orig_ts + nudge).isoformat(),
        })
        event_id += 1

    # -- Messiness C: late-arrival timestamps on ~0.5% of login events ----
    # These events have timestamps pushed 3-10 days into the future relative
    # to their natural position — simulating offline/mobile batched delivery.
    late_pool = [i for i in login_event_indices if i not in set(dupe_indices)]
    late_indices = mess_rng.sample(
        late_pool,
        k=int(len(login_event_indices) * LATE_EVENT_RATE),
    )
    for idx in late_indices:
        orig_ts = datetime.fromisoformat(events_rows[idx]["event_timestamp"])
        delay   = timedelta(days=mess_rng.randint(3, 10))
        events_rows[idx]["event_timestamp"] = (orig_ts + delay).isoformat()

    # Append dupes after all original rows (they'll be out of event_id order
    # with respect to their timestamp — another realism detail)
    events_rows.extend(dupe_rows)

    # ── Write CSVs ─────────────────────────────────────────────────────────
    os.makedirs(out_dir, exist_ok=True)

    with open(f"{out_dir}/users.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["user_id", "signup_date", "acquisition_channel", "country"])
        w.writeheader()
        w.writerows(users_rows)

    with open(f"{out_dir}/events.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["event_id", "user_id", "event_name", "event_timestamp"])
        w.writeheader()
        w.writerows(events_rows)

    with open(f"{out_dir}/subscriptions.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["subscription_id", "user_id", "plan", "mrr", "start_date", "end_date"])
        w.writeheader()
        w.writerows(subs_rows)

    # ── Summary ────────────────────────────────────────────────────────────
    paid_subs      = sum(1 for s in subs_rows if s["plan"] != "free")
    nulled_channels = len(user_indices_to_null)
    dupe_count      = len(dupe_rows)
    late_count      = len(late_indices)

    print("=" * 52)
    print(f"  Users:              {len(users_rows):>8,}")
    print(f"  Events (total):     {len(events_rows):>8,}  (incl. {dupe_count} dupes)")
    print(f"  Subscriptions:      {len(subs_rows):>8,}  ({paid_subs} paid)")
    print()
    print("  Messiness injected:")
    print(f"    Null channels:    {nulled_channels:>6,}  ({nulled_channels/len(users_rows):.1%} of users)")
    print(f"    Duplicate logins: {dupe_count:>6,}  ({dupe_count/len(login_event_indices):.1%} of logins)")
    print(f"    Late-arrival:     {late_count:>6,}  ({late_count/len(login_event_indices):.1%} of logins)")
    print()
    print(f"  Written to: {out_dir}/")
    print("=" * 52)


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Generate synthetic SaaS analytics data (v2)")
    parser.add_argument("--num-users", type=int,  default=8000)
    parser.add_argument("--seed",      type=int,  default=42)
    parser.add_argument("--out-dir",   type=str,  default="./data")
    parser.add_argument(
        "--sim-end", type=str, default=None,
        help="ISO date to treat as 'today', default = actual now",
    )
    args = parser.parse_args()

    sim_end = datetime.fromisoformat(args.sim_end) if args.sim_end else datetime.now()
    generate(args.num_users, args.seed, args.out_dir, sim_end)
