-- AIQG-117: per-dimension CLEAR counts beside the actor rollup.
--
-- THE BUG. event_metrics_actor_1h (008) keeps sum(clear_<dim>) for all six
-- CLEAR dimensions but a single count, count(clear_composite) AS clear_n, and
-- aiqg-dashboard-be divides every sum by it. A dimension can be NULL on a row
-- that has a composite: the gateway scores only what it can (tas-llm-router
-- pkg/clear/clear.go, composite = mean of the non-nil dimensions). Measured
-- 2026-11-30 on live real (non-simulated) traffic, rows with a composite but
-- no value for:
--   efficacy      790 of 21,998   every cache hit (no finish_reason) + some errors
--   cost          846             every cache hit (no usage) + unpriced models
--   reliability   4,246           every cache hit (no vendor attempt) + older rows
--   latency       3,490
--   assurance     3,539
-- So a team's Quality (efficacy) read low by the share of its requests that
-- were cache hits, and would read 0 for a team served entirely from cache.
--
-- WHY A SECOND AGGREGATE AND NOT A NEW COLUMN. A continuous aggregate cannot
-- gain a column; adding one means DROP and CREATE, and the CREATE can only
-- recompute from raw. event_metrics_actor_1h has no retention and on
-- 2026-11-30 held buckets from 2026-08-20, seven days older than raw
-- (90-day retention, 006, raw from 2026-08-27). Recreating it would erase
-- those days, and every later day as raw ages out between the drop and the
-- backfill. A cagg also cannot be INSERTed into, so the old rows cannot be
-- carried across by hand.
--
-- So this aggregate holds only the counts, grouped by exactly the same keys
-- as 008, one row per actor_1h row. aiqg-dashboard-be (0.50.0) joins it to
-- actor_1h on those keys and divides each sum by its own count; where no
-- matching row exists (hours older than raw, before this file was applied, or
-- a refresh racing the other aggregate's) it falls back to clear_n, which is
-- exactly what it computed before. request_count is carried so the reader can
-- tell a matching row from a stale one: the counts are used only when both
-- aggregates agree on how many requests the group had.
--
-- The reader also tolerates this aggregate not existing at all, so this file
-- and the dashboard image may land in either order.
--
-- NO RETENTION, like 008: the two must cover the same hours to join.
--
-- BACKFILL is not in this file, because the migrate Job re-runs every file.
-- Run timescaledb-migrations/backfill/010_actor_counts_backfill.sql once after
-- the first apply. It refreshes day by day with explicit bounds, starting at
-- the oldest raw chunk, never with a NULL start: a refresh over hours whose
-- raw chunks were dropped would compute nothing (here that only means those
-- hours keep falling back, but the rule is the rule).
--
-- Idempotent: IF NOT EXISTS / if_not_exists throughout.

CREATE MATERIALIZED VIEW IF NOT EXISTS aiqg.event_metrics_actor_counts_1h
WITH (timescaledb.continuous) AS
SELECT
    time_bucket('1 hour', time)                                          AS bucket,
    tenant_id,
    token_id,
    owner_sub,
    user_id,
    agent_id,
    source_app,
    workflow,
    vendor,
    model,
    count(*)                                                             AS request_count,
    count(clear_composite)                                               AS clear_composite_n,
    count(clear_cost)                                                    AS clear_cost_n,
    count(clear_latency)                                                 AS clear_latency_n,
    count(clear_efficacy)                                                AS clear_efficacy_n,
    count(clear_assurance)                                               AS clear_assurance_n,
    count(clear_reliability)                                             AS clear_reliability_n
FROM aiqg.event_metrics
GROUP BY time_bucket('1 hour', time), tenant_id, token_id, owner_sub, user_id,
         agent_id, source_app, workflow, vendor, model
WITH NO DATA;

-- The same window and schedule as 008, so the two advance together.
SELECT add_continuous_aggregate_policy('aiqg.event_metrics_actor_counts_1h',
    start_offset      => INTERVAL '4 hours',
    end_offset        => INTERVAL '1 hour',
    schedule_interval => INTERVAL '5 minutes',
    if_not_exists     => TRUE
);

-- The reader looks rows up by (tenant_id, bucket) and then matches the actor
-- keys, a handful of rows per tenant-hour.
CREATE INDEX IF NOT EXISTS event_metrics_actor_counts_1h_tenant_bucket
    ON aiqg.event_metrics_actor_counts_1h (tenant_id, bucket DESC);
