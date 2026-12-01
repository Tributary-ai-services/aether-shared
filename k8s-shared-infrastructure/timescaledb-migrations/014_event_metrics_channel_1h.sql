-- Industry packs phase 4: the hourly per-channel rollup behind Home's
-- "By channel" widget.
--
-- WHERE THE CHANNEL LIVES. A request's channel (app, web, vehicle, web chat,
-- sms, ...) is not a promoted column. Simulate volume writes it at
-- raw->'data'->>'channel'; live gateway traffic carries it as a free-form
-- label at raw->'data'->'labels'->>'channel'. The first non-empty of the two
-- is the channel; a request with neither has none and is not in this rollup.
--
-- WHY A ROLLUP AND NOT A RAW READ. Reading the channel means detoasting
-- `raw` on every row. Measured 2026-12-01 on EV Motors (d3ea7d6d-...),
-- 136,710 channel-tagged rows in the 30-day window: the per-channel GROUP BY
-- straight from event_metrics took 6.5 s warm and 50 s cold, all of it in
-- reading `raw` (the same aggregate without touching raw, grouped by
-- source_app, took 0.37 s). Home's widgets have a budget of a few hundred
-- milliseconds. This aggregate pays the detoast once per hour on refresh;
-- the widget then reads at most 24 rows per channel per day.
--
-- WHAT IT HOLDS, per hour, tenant and channel:
--   request_count, error_count (status other than success, as the actor
--     rollup counts errors), cost_usd (cache-aware cost where present, the
--     same fallback as every Timescale reader), and the sum and count of
--     clear_efficacy, so the reader gets the mean over SCORED requests
--     (013's lesson: never weight a mean by requests that carry no score).
--   A latency histogram: latency_n and one cumulative count per edge
--     (lat_le_<ms>: requests with end_to_end_ms at or under the edge). A
--     percentile cannot be merged across hours, so the reader interpolates
--     p95 inside the bucket that crosses 95%. Edges run to 300 s because
--     simulated help-center traffic has a p95 near 62 s.
--
-- NO RETENTION here; raw has 90 days (006) and the widget reads at most 90.
--
-- BACKFILL is not in this file (the migrate Job re-runs every file). Run
-- timescaledb-migrations/backfill/014_channel_1h_backfill.sql once after the
-- first apply; it refreshes day by day from the oldest raw chunk, never with
-- a NULL start.
--
-- aiqg-dashboard-be reads it for the by_channel Home widget and
-- /metrics/channels, and tolerates it not existing (the widget is then
-- withheld), so the image and this file may land in either order.
--
-- Idempotent: IF NOT EXISTS / if_not_exists throughout.

CREATE MATERIALIZED VIEW IF NOT EXISTS aiqg.event_metrics_channel_1h
WITH (timescaledb.continuous) AS
SELECT
    time_bucket('1 hour', time)                                                              AS bucket,
    tenant_id,
    COALESCE(NULLIF(raw->'data'->>'channel', ''), NULLIF(raw->'data'->'labels'->>'channel', '')) AS channel,
    count(*)                                                                                 AS request_count,
    count(*) FILTER (WHERE status IS DISTINCT FROM 'success')                                AS error_count,
    sum(COALESCE(cache_aware_total_cost_usd, total_cost_usd, 0))                             AS cost_usd,
    sum(clear_efficacy)                                                                      AS clear_efficacy_sum,
    count(clear_efficacy)                                                                    AS clear_efficacy_n,
    count(end_to_end_ms)                                                                     AS latency_n,
    count(*) FILTER (WHERE end_to_end_ms <= 250)                                             AS lat_le_250,
    count(*) FILTER (WHERE end_to_end_ms <= 500)                                             AS lat_le_500,
    count(*) FILTER (WHERE end_to_end_ms <= 1000)                                            AS lat_le_1000,
    count(*) FILTER (WHERE end_to_end_ms <= 2000)                                            AS lat_le_2000,
    count(*) FILTER (WHERE end_to_end_ms <= 3000)                                            AS lat_le_3000,
    count(*) FILTER (WHERE end_to_end_ms <= 5000)                                            AS lat_le_5000,
    count(*) FILTER (WHERE end_to_end_ms <= 7500)                                            AS lat_le_7500,
    count(*) FILTER (WHERE end_to_end_ms <= 10000)                                           AS lat_le_10000,
    count(*) FILTER (WHERE end_to_end_ms <= 15000)                                           AS lat_le_15000,
    count(*) FILTER (WHERE end_to_end_ms <= 20000)                                           AS lat_le_20000,
    count(*) FILTER (WHERE end_to_end_ms <= 30000)                                           AS lat_le_30000,
    count(*) FILTER (WHERE end_to_end_ms <= 45000)                                           AS lat_le_45000,
    count(*) FILTER (WHERE end_to_end_ms <= 60000)                                           AS lat_le_60000,
    count(*) FILTER (WHERE end_to_end_ms <= 90000)                                           AS lat_le_90000,
    count(*) FILTER (WHERE end_to_end_ms <= 120000)                                          AS lat_le_120000,
    count(*) FILTER (WHERE end_to_end_ms <= 180000)                                          AS lat_le_180000,
    count(*) FILTER (WHERE end_to_end_ms <= 300000)                                          AS lat_le_300000
FROM aiqg.event_metrics
WHERE COALESCE(NULLIF(raw->'data'->>'channel', ''), NULLIF(raw->'data'->'labels'->>'channel', '')) IS NOT NULL
GROUP BY 1, 2, 3
WITH NO DATA;

-- The same window and schedule as the other hourly rollups (004, 013).
SELECT add_continuous_aggregate_policy('aiqg.event_metrics_channel_1h',
    start_offset      => INTERVAL '4 hours',
    end_offset        => INTERVAL '1 hour',
    schedule_interval => INTERVAL '5 minutes',
    if_not_exists     => TRUE
);

-- The reader sums one tenant's buckets over a window.
CREATE INDEX IF NOT EXISTS event_metrics_channel_1h_tenant_bucket
    ON aiqg.event_metrics_channel_1h (tenant_id, bucket DESC);
