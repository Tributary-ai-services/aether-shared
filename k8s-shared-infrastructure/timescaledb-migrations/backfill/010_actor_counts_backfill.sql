-- One-time backfill for 010_event_metrics_actor_counts_1h.sql (AIQG-117).
--
-- NOT a migration: it lives outside the migrations directory so the migrate
-- Job, which re-runs every file there, never runs it. Run it by hand once
-- after 010 is first applied:
--
--   kubectl -n tas-shared exec -i timescaledb-shared-0 -- \
--     sh -c 'psql -U "$POSTGRES_USER" -d tas_events' < 010_actor_counts_backfill.sql
--
-- It refreshes the new aggregate one UTC day at a time, from the start of the
-- oldest raw chunk still on disk to the last whole hour. Never with a NULL
-- start, and never before the oldest chunk: a refresh over hours whose raw
-- chunks retention dropped computes nothing for them. (Here that would only
-- leave those hours on the clear_n fallback, but the rule in 006 stands.)
-- The hours of event_metrics_actor_1h older than raw get no counts row and
-- keep reading exactly as before; that is the history 010 exists to keep.
--
-- Idempotent and cheap: on a re-run every window is already materialized and
-- each CALL is a no-op ("already up-to-date"). Do not run it inside a
-- transaction (no psql -1): refresh_continuous_aggregate refuses one.

\set ON_ERROR_STOP 1

SELECT min(range_start) AS raw_start
  FROM timescaledb_information.chunks
 WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'event_metrics' \gset

\echo refreshing aiqg.event_metrics_actor_counts_1h from :raw_start, one day per call

SELECT format('CALL refresh_continuous_aggregate(%L, %L::timestamptz, %L::timestamptz)',
              'aiqg.event_metrics_actor_counts_1h', d, LEAST(d + INTERVAL '1 day', date_trunc('hour', now())))
  FROM generate_series(:'raw_start'::timestamptz, date_trunc('hour', now()) - INTERVAL '1 hour', INTERVAL '1 day') AS d
\gexec

-- Check: over every hour the counts aggregate covers, it has one row per
-- actor_1h row, and the request counts agree.
SELECT count(*)                                                  AS actor_rows,
       count(n.bucket)                                           AS with_counts,
       count(*) FILTER (WHERE n.request_count <> a.request_count) AS disagree
  FROM aiqg.event_metrics_actor_1h a
  LEFT JOIN aiqg.event_metrics_actor_counts_1h n
    ON n.tenant_id = a.tenant_id AND n.bucket = a.bucket
   AND n.token_id IS NOT DISTINCT FROM a.token_id AND n.owner_sub IS NOT DISTINCT FROM a.owner_sub
   AND n.user_id IS NOT DISTINCT FROM a.user_id AND n.agent_id IS NOT DISTINCT FROM a.agent_id
   AND n.source_app IS NOT DISTINCT FROM a.source_app AND n.workflow IS NOT DISTINCT FROM a.workflow
   AND n.vendor IS NOT DISTINCT FROM a.vendor AND n.model IS NOT DISTINCT FROM a.model
 WHERE a.bucket >= :'raw_start'::timestamptz;
