-- One-time backfill for 014_event_metrics_channel_1h.sql (industry packs
-- phase 4, Home "By channel").
--
-- NOT a migration: it lives outside the migrations directory so the migrate
-- Job, which re-runs every file there, never runs it. Run it by hand once
-- after 014 is first applied:
--
--   kubectl -n tas-shared exec -i timescaledb-shared-0 -- \
--     sh -c 'psql -U "$POSTGRES_USER" -d tas_events' < 014_channel_1h_backfill.sql
--
-- It refreshes the new aggregate one UTC day at a time, from the start of the
-- oldest raw chunk still on disk to the last whole hour. Never with a NULL
-- start (006's trap). Each day detoasts that day's `raw` once; on EV Motors'
-- ~137k tagged rows the whole run is on the order of a minute.
--
-- Idempotent: on a re-run every window is already materialized and each CALL
-- is a no-op. Do not run it inside a transaction (no psql -1):
-- refresh_continuous_aggregate refuses one.

\set ON_ERROR_STOP 1

SELECT min(range_start) AS raw_start
  FROM timescaledb_information.chunks
 WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'event_metrics' \gset

\echo refreshing aiqg.event_metrics_channel_1h from :raw_start, one day per call

SELECT format('CALL refresh_continuous_aggregate(%L, %L::timestamptz, %L::timestamptz)',
              'aiqg.event_metrics_channel_1h', d, LEAST(d + INTERVAL '1 day', date_trunc('hour', now())))
  FROM generate_series(:'raw_start'::timestamptz, date_trunc('hour', now()) - INTERVAL '1 hour', INTERVAL '1 day') AS d
\gexec

-- Check: per tenant and channel over the last 30 days (whole hours),
-- the rollup's request count and efficacy mean equal raw's. Expect
-- rollup_requests = raw_requests and rollup_efficacy = raw_efficacy on
-- every row (the newest hour may lag by one scheduled refresh).
WITH w AS (SELECT date_trunc('hour', now()) - INTERVAL '30 days' AS f, date_trunc('hour', now()) - INTERVAL '1 hour' AS t),
r AS (
  SELECT tenant_id, COALESCE(NULLIF(raw->'data'->>'channel', ''), NULLIF(raw->'data'->'labels'->>'channel', '')) AS channel,
         count(*) AS n, round(avg(clear_efficacy), 4) AS eff
    FROM aiqg.event_metrics, w WHERE time >= w.f AND time < w.t
   GROUP BY 1, 2)
SELECT c.tenant_id, c.channel, sum(c.request_count) AS rollup_requests, r.n AS raw_requests,
       round(sum(c.clear_efficacy_sum)::numeric / NULLIF(sum(c.clear_efficacy_n), 0), 4) AS rollup_efficacy, r.eff AS raw_efficacy
  FROM aiqg.event_metrics_channel_1h c
  CROSS JOIN w
  JOIN r ON r.tenant_id = c.tenant_id AND r.channel = c.channel
 WHERE c.bucket >= w.f AND c.bucket < w.t
 GROUP BY c.tenant_id, c.channel, r.n, r.eff
 ORDER BY 1, 2;
