-- One-time backfill for 015_event_simulated_column.sql.
--
-- NOT a migration: it lives outside the migrations directory so the migrate
-- Job, which re-runs every file there, never runs it. Run it by hand.
--
-- ROLLOUT ORDER. The column is not read by anything until step 5, and step 5
-- refuses to happen until step 4 has recorded its marker, so there is never a
-- window in which a reader sees a half-filled column.
--   1. Apply the column: this repo's 015 (migrate Job) or tas-spark-jobs
--      migrations/005_simulated_column.sql by hand. Either is enough.
--   2. Deploy the writers, in either order:
--        * tas-spark-jobs 0.7.0 (maps raw.data.simulated into the column;
--          its INSERT names the column, so it must come after step 1);
--        * aiqg-dashboard-be with "simulator writes the simulated column"
--          (writes true on events and tool calls; it checks which columns
--          exist, so it may land before step 1 too).
--   3. Run this script. It fills the rows written before step 2.
--   4. This script records event_metrics_simulated_column in
--      aiqg.backfill_status (phase 5) only after its verification passes.
--   5. Deploy the aiqg-dashboard-be release whose readers use the column.
--      Check the marker first:
--        SELECT * FROM aiqg.backfill_status WHERE name = 'event_metrics_simulated_column';
--
-- HOW TO RUN. The simulation tokens live in the Postgres `aiqg` database, so
-- they are passed in as a psql variable (tenant|token pairs):
--
--   TOKENS=$(kubectl -n tas-shared exec postgres-shared-0 -- sh -c \
--     'psql -U "$POSTGRES_USER" -d aiqg -Atc "SELECT COALESCE(string_agg(tenant_id::text || chr(124) || token_id::text, chr(44)), chr(32)) FROM aiqg.simulation_token"')
--   kubectl -n tas-shared exec -i timescaledb-shared-0 -- \
--     sh -c "psql -U \"\$POSTGRES_USER\" -d tas_events -v sim_tokens='{$TOKENS}'" \
--     < 015_simulated_backfill.sql
--
-- Do not run it inside a transaction (no psql -1): phase 1 commits per hour
-- and refresh_continuous_aggregate refuses a transaction block. Do not start
-- a Simulate volume run or a "Clear simulated" while it runs: the tool-call
-- phase reads the token list as it was when you started.
--
-- WHAT IT DOES
--  1. event_metrics, hour by hour from the oldest raw chunk: sets
--     simulated = true where raw->'data'->>'simulated' = 'true' and the
--     column is still false. It reads raw once per row (the one full detoast
--     this column exists to make the last one).
--  2. tool_call_events, day by day: sets simulated = true where
--     (tenant_id, token_id) is one of the simulation tokens.
--  3. Refreshes every continuous aggregate over each UTC day phases 1-2
--     touched. None of them reads `simulated`, so no value changes; but each
--     UPDATE left an invalidation for its hour, and a pending invalidation is
--     destructive once retention has dropped the raw rows under it (006's
--     trap: the next refresh of that hour would recompute it from nothing).
--     Clearing them now, while raw is there, recomputes from the same rows.
--  4. Verifies, over the whole retained window, that the column and the
--     read-time definition agree on every row of both tables, in both
--     directions, and that no writer older than step 2 inserted a row in the
--     last 30 minutes. Any disagreement raises and the marker is NOT recorded.
--  5. Records event_metrics_simulated_column in aiqg.backfill_status.
--
-- Idempotent: a re-run updates no rows (every UPDATE requires the column to
-- be false and the definition true), refreshes nothing new, and upserts the
-- marker. Re-run it if phase 4 fails after a late writer deploy.
--
-- Measured on a copy of production taken 2026-12-10 (162,352 events of which
-- 136,710 simulated; 47,997 tool calls of which 46,922 simulated; timescale
-- 2.13.0-pg15): see the PR for the timings.

\set ON_ERROR_STOP 1

\if :{?sim_tokens}
\else
\echo 'sim_tokens is not set: pass -v sim_tokens=... (see the header). Nothing done.'
\quit
\endif

SELECT min(range_start) AS raw_start
  FROM timescaledb_information.chunks
 WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'event_metrics' \gset

CREATE TEMP TABLE IF NOT EXISTS sim015_days (day timestamptz PRIMARY KEY);
CREATE TEMP TABLE IF NOT EXISTS sim015_counts (events bigint, tool_calls bigint);
TRUNCATE sim015_days;
TRUNCATE sim015_counts;
INSERT INTO sim015_counts VALUES (0, 0);
DROP TABLE IF EXISTS sim015_tokens;
CREATE TEMP TABLE sim015_tokens AS
SELECT split_part(p, '|', 1) AS tenant_id, split_part(p, '|', 2)::uuid AS token_id
  FROM unnest(:'sim_tokens'::text[]) AS p
 WHERE p LIKE '%|%';
SELECT count(*) AS simulation_tokens FROM sim015_tokens;

\echo phase 1: event_metrics hour by hour from :raw_start

DO $$
DECLARE
  h    timestamptz;
  stop timestamptz := date_trunc('hour', now()) + INTERVAL '1 hour';
  n    bigint;
  tot  bigint := 0;
BEGIN
  SELECT min(range_start) INTO h
    FROM timescaledb_information.chunks
   WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'event_metrics';
  WHILE h < stop LOOP
    UPDATE aiqg.event_metrics SET simulated = true
     WHERE time >= h AND time < h + INTERVAL '1 hour'
       AND NOT simulated
       AND raw->'data'->>'simulated' = 'true';
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n > 0 THEN
      tot := tot + n;
      INSERT INTO sim015_days VALUES (date_trunc('day', h)) ON CONFLICT DO NOTHING;
    END IF;
    COMMIT;
    IF h = date_trunc('day', h) THEN
      RAISE NOTICE '% done: % event rows so far', h::date, tot;
    END IF;
    h := h + INTERVAL '1 hour';
  END LOOP;
  UPDATE sim015_counts SET events = tot;
  COMMIT;
  RAISE NOTICE 'phase 1 complete: % event rows set simulated', tot;
END $$;

\echo phase 2: tool_call_events day by day

DO $$
DECLARE
  d    timestamptz;
  stop timestamptz := date_trunc('day', now()) + INTERVAL '1 day';
  n    bigint;
  tot  bigint := 0;
BEGIN
  SELECT date_trunc('day', min(range_start)) INTO d
    FROM timescaledb_information.chunks
   WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'tool_call_events';
  WHILE d IS NOT NULL AND d < stop LOOP
    UPDATE aiqg.tool_call_events e SET simulated = true
      FROM sim015_tokens t
     WHERE e.occurred_at >= d AND e.occurred_at < d + INTERVAL '1 day'
       AND NOT e.simulated
       AND e.tenant_id = t.tenant_id AND e.token_id = t.token_id;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n > 0 THEN
      tot := tot + n;
      INSERT INTO sim015_days VALUES (d) ON CONFLICT DO NOTHING;
    END IF;
    COMMIT;
    d := d + INTERVAL '1 day';
  END LOOP;
  UPDATE sim015_counts SET tool_calls = tot;
  COMMIT;
  RAISE NOTICE 'phase 2 complete: % tool-call rows set simulated', tot;
END $$;

\echo phase 3: clearing the invalidations phases 1-2 left, one rollup-day per call
-- Minute rollup first: event_metrics_1h is built from it. Only rollups that
-- exist are refreshed. Days with no UPDATE have no new invalidation and are
-- skipped.
SELECT format('CALL refresh_continuous_aggregate(%L, %L::timestamptz, %L::timestamptz)',
              v.view, d.day, LEAST(d.day + INTERVAL '1 day', date_trunc(v.unit, now())))
  FROM sim015_days d
  CROSS JOIN (VALUES (1, 'aiqg.event_metrics_1m', 'minute'), (2, 'aiqg.event_metrics_1h', 'hour'),
                     (3, 'aiqg.event_metrics_model_1h', 'hour'), (4, 'aiqg.event_metrics_actor_1h', 'hour'),
                     (5, 'aiqg.event_metrics_actor_counts_1h', 'hour'), (6, 'aiqg.event_metrics_cache_1h', 'hour'),
                     (7, 'aiqg.event_metrics_clear_1h', 'hour'), (8, 'aiqg.event_metrics_channel_1h', 'hour'),
                     (9, 'aiqg.tool_call_1h', 'hour')) AS v(ord, view, unit)
 WHERE to_regclass(v.view) IS NOT NULL
   AND d.day < date_trunc(v.unit, now())
 ORDER BY d.day, v.ord
\gexec

\echo phase 4: verifying column = definition on every retained row

DO $$
DECLARE
  ev_miss bigint; ev_extra bigint; tc_miss bigint; tc_extra bigint; stale bigint;
BEGIN
  SELECT count(*) FILTER (WHERE NOT simulated AND COALESCE(raw->'data'->>'simulated', '') = 'true'),
         count(*) FILTER (WHERE simulated AND COALESCE(raw->'data'->>'simulated', '') <> 'true')
    INTO ev_miss, ev_extra
    FROM aiqg.event_metrics;
  SELECT count(*) FILTER (WHERE NOT e.simulated AND t.token_id IS NOT NULL),
         count(*) FILTER (WHERE e.simulated AND t.token_id IS NULL)
    INTO tc_miss, tc_extra
    FROM aiqg.tool_call_events e
    LEFT JOIN sim015_tokens t ON t.tenant_id = e.tenant_id AND t.token_id = e.token_id;
  RAISE NOTICE 'event_metrics: % stamped rows still false, % true rows without the stamp', ev_miss, ev_extra;
  RAISE NOTICE 'tool_call_events: % simulation-token rows still false, % true rows without a simulation token', tc_miss, tc_extra;
  IF ev_miss + ev_extra + tc_miss + tc_extra > 0 THEN
    SELECT count(*) INTO stale FROM aiqg.event_metrics
     WHERE time > now() - INTERVAL '30 minutes'
       AND NOT simulated AND raw->'data'->>'simulated' = 'true';
    RAISE EXCEPTION 'column and definition disagree (% recent event rows look like an old writer). Deploy the step-2 writers, then re-run this script. Marker NOT recorded.', stale;
  END IF;
END $$;

\echo phase 5: recording the marker

INSERT INTO aiqg.backfill_status (name, covered_from, covered_to, rows_updated, note)
SELECT 'event_metrics_simulated_column', :'raw_start'::timestamptz, now(), events + tool_calls,
       format('015: simulated filled on %s event and %s tool-call rows; verified equal to the read-time definition', events, tool_calls)
  FROM sim015_counts
ON CONFLICT (name) DO UPDATE SET completed_at = now(), covered_from = EXCLUDED.covered_from,
       covered_to = EXCLUDED.covered_to, rows_updated = aiqg.backfill_status.rows_updated + EXCLUDED.rows_updated,
       note = EXCLUDED.note;

SELECT * FROM aiqg.backfill_status WHERE name = 'event_metrics_simulated_column';
