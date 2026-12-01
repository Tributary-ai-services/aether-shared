-- One-time backfill for 013_event_metrics_clear_1h.sql (AIQG-121).
--
-- NOT a migration: it lives outside the migrations directory so the migrate
-- Job, which re-runs every file there, never runs it. Run it by hand once
-- after 013 is first applied:
--
--   kubectl -n tas-shared exec -i timescaledb-shared-0 -- \
--     sh -c 'psql -U "$POSTGRES_USER" -d tas_events' < 013_clear_1h_backfill.sql
--
-- It refreshes the new aggregate one UTC day at a time, from the start of the
-- oldest raw chunk still on disk to the last whole hour. Never with a NULL
-- start, and never before the oldest chunk: a refresh over hours whose raw
-- chunks retention dropped computes nothing for them (006's trap). The hours
-- of event_metrics_1h older than raw get no row here and keep reading
-- event_metrics_1h's own value; that is the history 013 exists to keep.
--
-- Only the new aggregate is refreshed; event_metrics_1h is not touched.
--
-- Idempotent and cheap: on a re-run every window is already materialized and
-- each CALL is a no-op. Do not run it inside a transaction (no psql -1):
-- refresh_continuous_aggregate refuses one.

\set ON_ERROR_STOP 1

SELECT min(range_start) AS raw_start
  FROM timescaledb_information.chunks
 WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'event_metrics' \gset

\echo refreshing aiqg.event_metrics_clear_1h from :raw_start, one day per call

SELECT format('CALL refresh_continuous_aggregate(%L, %L::timestamptz, %L::timestamptz)',
              'aiqg.event_metrics_clear_1h', d, LEAST(d + INTERVAL '1 day', date_trunc('hour', now())))
  FROM generate_series(:'raw_start'::timestamptz, date_trunc('hour', now()) - INTERVAL '1 hour', INTERVAL '1 day') AS d
\gexec

-- Check 1: over every hour both cover, one clear_1h row per event_metrics_1h
-- row, request counts agreeing. Expect with_sums = hourly_rows and
-- disagree = 0, except possibly the newest hour or two if a scheduled
-- refresh of one aggregate ran between the other's (the reader falls back
-- on exactly those rows).
SELECT count(*)                                                  AS hourly_rows,
       count(n.bucket)                                           AS with_sums,
       count(*) FILTER (WHERE n.request_count <> h.request_count) AS disagree
  FROM aiqg.event_metrics_1h h
  LEFT JOIN aiqg.event_metrics_clear_1h n
    ON n.tenant_id = h.tenant_id AND n.bucket = h.bucket
   AND n.workflow IS NOT DISTINCT FROM h.workflow AND n.vendor IS NOT DISTINCT FROM h.vendor
 WHERE h.bucket >= :'raw_start'::timestamptz;

-- Check 2: per tenant over the last 30 days, the efficacy the rollup now
-- gives (sum / count) equals the raw mean; old_weighted is what
-- event_metrics_1h alone gave.
SELECT n.tenant_id,
       round(sum(n.clear_efficacy_sum)::numeric / NULLIF(sum(n.clear_efficacy_n), 0), 4) AS fixed,
       (SELECT round(avg(clear_efficacy), 4) FROM aiqg.event_metrics e
         WHERE e.tenant_id = n.tenant_id AND e.time >= date_trunc('hour', now()) - INTERVAL '30 days'
           AND e.time < date_trunc('hour', now()) - INTERVAL '1 hour')                    AS raw,
       (SELECT round(sum(h.avg_efficacy * h.request_count) / NULLIF(sum(h.request_count), 0), 4)
          FROM aiqg.event_metrics_1h h
         WHERE h.tenant_id = n.tenant_id AND h.bucket >= date_trunc('hour', now()) - INTERVAL '30 days'
           AND h.bucket < date_trunc('hour', now()) - INTERVAL '1 hour')                   AS old_weighted
  FROM aiqg.event_metrics_clear_1h n
 WHERE n.bucket >= date_trunc('hour', now()) - INTERVAL '30 days'
   AND n.bucket < date_trunc('hour', now()) - INTERVAL '1 hour'
 GROUP BY n.tenant_id
 ORDER BY n.tenant_id;
