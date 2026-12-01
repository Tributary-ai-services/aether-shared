-- AIQG-121: per-dimension CLEAR sums and counts beside event_metrics_1h.
--
-- THE BUG. event_metrics_1h (004) is built from event_metrics_1m and stores
-- each CLEAR dimension as
--     sum(avg_X_1m * request_count) / sum(request_count)
-- A minute whose avg_X is NULL (every request in it a cache hit, which has a
-- composite but no efficacy, cost or reliability; or a blocked request with
-- no scores at all) drops out of the numerator but stays in the denominator,
-- so the hourly value reads low by the share of such minutes. The 1m rollup
-- keeps no per-dimension count, so the 1h rollup cannot be corrected from
-- it. Measured 2026-11-30, 30 days, mean of raw clear_efficacy vs the
-- rollup-weighted value: EV Motors 83.66 vs 83.60, tenant 65ea3247 97.37 vs
-- 96.74, a689c0b2 81.54 vs 78.52. Small, and it grows with the hit rate.
--
-- WHY A SECOND AGGREGATE AND NOT A FIX TO 004. A continuous aggregate cannot
-- gain a column or change its definition; that means DROP and CREATE, and the
-- CREATE can only recompute from raw. event_metrics_1h has no retention and
-- holds buckets from 2026-05-27, while raw starts 2026-08-27 (90 days, 006).
-- Recreating it would erase three months of history. This is the pattern
-- 010 (event_metrics_actor_counts_1h) set for the same bug in the actor
-- rollup.
--
-- So this aggregate holds, per hour and per (tenant_id, workflow, vendor) --
-- exactly event_metrics_1h's grouping -- the sum and the count of each of
-- the six dimensions, straight from raw. aiqg-dashboard-be (0.51.0) joins it
-- to event_metrics_1h on those keys and, where a row exists and both agree
-- on request_count, divides each sum by its own count; otherwise (hours older
-- than raw, before the backfill, or a refresh of one racing the other) it
-- falls back to event_metrics_1h's value weighted by its request_count. The
-- reader also tolerates this aggregate not existing, so the image and this
-- file may land in either order.
--
-- aiqg_mcp.usage_1h (005) is NOT repointed. Its only consumer, aiqg-data-mcp,
-- reads request_count, cost, tokens and latency from it, never the CLEAR
-- columns; and 005 is re-run by the migrate Job before this file on every
-- apply, so a repoint here would flip the view's definition back and forth
-- on each run. The view keeps reading event_metrics_1h as it always has.
--
-- NO RETENTION, like 004's rollups: the two must cover the same hours to
-- join, and the history beyond raw is what the fallback serves.
--
-- BACKFILL is not in this file, because the migrate Job re-runs every file.
-- Run timescaledb-migrations/backfill/013_clear_1h_backfill.sql once after
-- the first apply. It refreshes day by day with explicit bounds from the
-- oldest raw chunk, never with a NULL start (006's trap).
--
-- Idempotent: IF NOT EXISTS / if_not_exists throughout.

CREATE MATERIALIZED VIEW IF NOT EXISTS aiqg.event_metrics_clear_1h
WITH (timescaledb.continuous) AS
SELECT
    time_bucket('1 hour', time)                                          AS bucket,
    tenant_id,
    workflow,
    vendor,
    count(*)                                                             AS request_count,
    sum(clear_composite)                                                 AS clear_composite_sum,
    count(clear_composite)                                               AS clear_composite_n,
    sum(clear_cost)                                                      AS clear_cost_sum,
    count(clear_cost)                                                    AS clear_cost_n,
    sum(clear_latency)                                                   AS clear_latency_sum,
    count(clear_latency)                                                 AS clear_latency_n,
    sum(clear_efficacy)                                                  AS clear_efficacy_sum,
    count(clear_efficacy)                                                AS clear_efficacy_n,
    sum(clear_assurance)                                                 AS clear_assurance_sum,
    count(clear_assurance)                                               AS clear_assurance_n,
    sum(clear_reliability)                                               AS clear_reliability_sum,
    count(clear_reliability)                                             AS clear_reliability_n
FROM aiqg.event_metrics
GROUP BY time_bucket('1 hour', time), tenant_id, workflow, vendor
WITH NO DATA;

-- The same window and schedule as event_metrics_1h (004), so the two
-- advance together.
SELECT add_continuous_aggregate_policy('aiqg.event_metrics_clear_1h',
    start_offset      => INTERVAL '4 hours',
    end_offset        => INTERVAL '1 hour',
    schedule_interval => INTERVAL '5 minutes',
    if_not_exists     => TRUE
);

-- The reader looks rows up by (tenant_id, bucket) and matches workflow and
-- vendor, a handful of rows per tenant-hour.
CREATE INDEX IF NOT EXISTS event_metrics_clear_1h_tenant_bucket
    ON aiqg.event_metrics_clear_1h (tenant_id, bucket DESC);
