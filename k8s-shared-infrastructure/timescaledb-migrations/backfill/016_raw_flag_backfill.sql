-- One-time backfill for 016_event_raw_flag_columns.sql.
--
-- NOT a migration: it lives outside the migrations directory so the migrate
-- Job, which re-runs every file there, never runs it. Run it by hand.
--
-- ROLLOUT ORDER. The dashboard reads the columns only once step 4 has
-- recorded its marker (it checks at read time and reads raw until then), so
-- no reader ever sees a half-filled column.
--   1. Apply the columns: this repo's 016 (migrate Job) or tas-spark-jobs
--      migrations/006_raw_flag_columns.sql by hand. Either is enough.
--   2. Deploy the writers, in either order:
--        * tas-spark-jobs 0.8.0 (computes the columns from raw in its INSERT,
--          which names them, so it must come after step 1);
--        * aiqg-dashboard-be with "simulator writes the raw-flag columns"
--          (computes them from raw the same way; it checks which columns
--          exist, so it may land before step 1 too).
--   3. Run this script. It fills the rows written before step 2.
--   4. This script records event_metrics_raw_flag_columns in
--      aiqg.backfill_status (phase 4) only after its verification passes.
--      From then on the dashboard's Model selection reads use the columns.
--
-- HOW TO RUN:
--   kubectl -n tas-shared exec -i timescaledb-shared-0 -- \
--     sh -c 'psql -U "$POSTGRES_USER" -d tas_events' < 016_raw_flag_backfill.sql
--
-- Do not run it inside a transaction (no psql -1): phase 1 commits per hour
-- and refresh_continuous_aggregate refuses a transaction block.
--
-- WHAT IT DOES
--  1. event_metrics, hour by hour from the oldest raw chunk: sets all six
--     columns from raw on every row where any of them differs from its
--     definition. Reads raw once per row.
--  2. Refreshes every continuous aggregate over each UTC day phase 1
--     touched. None of them reads these columns, so no value changes; but
--     each UPDATE left an invalidation for its hour, and a pending
--     invalidation is destructive once retention has dropped the raw rows
--     under it (006's trap). Clearing them now, while raw is there,
--     recomputes from the same rows.
--  3. Verifies, over the whole retained window, that every column equals
--     its definition on every row, that the three flags also equal the
--     readers' `::boolean` spelling, and that the existing source_app column
--     equals raw.data.source_app (the readers move their denylist to it at
--     the same time; it is not filled here, the writers have always set it,
--     and it was equal on every production row on 2026-12-11). Any disagreement raises and the marker
--     is NOT recorded.
--  4. Records event_metrics_raw_flag_columns in aiqg.backfill_status.
--
-- Idempotent: a re-run updates no rows (the UPDATE requires a difference),
-- refreshes nothing new, and upserts the marker. Re-run it if phase 3 fails
-- after a late writer deploy.

\set ON_ERROR_STOP 1

SELECT min(range_start) AS raw_start
  FROM timescaledb_information.chunks
 WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'event_metrics' \gset

CREATE TEMP TABLE IF NOT EXISTS rf016_days (day timestamptz PRIMARY KEY);
CREATE TEMP TABLE IF NOT EXISTS rf016_counts (events bigint);
TRUNCATE rf016_days;
TRUNCATE rf016_counts;
INSERT INTO rf016_counts VALUES (0);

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
    UPDATE aiqg.event_metrics e
       SET synthetic = f.synthetic, tools_declared = f.tools_declared, schema_requested = f.schema_requested,
           locale = f.locale, locale_tier = f.locale_tier, pack = f.pack
      FROM (SELECT m.time, m.tenant_id, m.response_event_id,
                   COALESCE(x.d->>'synthetic', '') = 'true'        AS synthetic,
                   COALESCE(x.d->>'tools_declared', '') = 'true'   AS tools_declared,
                   COALESCE(x.d->>'schema_requested', '') = 'true' AS schema_requested,
                   NULLIF(BTRIM(COALESCE(NULLIF(x.d->>'target_locale', ''), NULLIF(x.d->'labels'->>'target_locale', ''),
                                         x.d->'labels'->>'locale')), '') AS locale,
                   x.d->>'locale_tier'                             AS locale_tier,
                   x.d->>'pack'                                    AS pack,
                   m.synthetic AS c_synthetic, m.tools_declared AS c_tools, m.schema_requested AS c_schema,
                   m.locale AS c_locale, m.locale_tier AS c_tier, m.pack AS c_pack
              FROM aiqg.event_metrics m
              CROSS JOIN LATERAL (SELECT m.raw->'data' AS d OFFSET 0) x
             WHERE m.time >= h AND m.time < h + INTERVAL '1 hour') f
     WHERE e.time = f.time AND e.tenant_id = f.tenant_id AND e.response_event_id = f.response_event_id
       AND e.time >= h AND e.time < h + INTERVAL '1 hour'
       AND (f.c_synthetic IS DISTINCT FROM f.synthetic OR f.c_tools IS DISTINCT FROM f.tools_declared
            OR f.c_schema IS DISTINCT FROM f.schema_requested OR f.c_locale IS DISTINCT FROM f.locale
            OR f.c_tier IS DISTINCT FROM f.locale_tier OR f.c_pack IS DISTINCT FROM f.pack);
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n > 0 THEN
      tot := tot + n;
      INSERT INTO rf016_days VALUES (date_trunc('day', h)) ON CONFLICT DO NOTHING;
    END IF;
    COMMIT;
    IF h = date_trunc('day', h) THEN
      RAISE NOTICE '% done: % event rows so far', h::date, tot;
    END IF;
    h := h + INTERVAL '1 hour';
  END LOOP;
  UPDATE rf016_counts SET events = tot;
  COMMIT;
  RAISE NOTICE 'phase 1 complete: % event rows filled', tot;
END $$;

\echo phase 2: clearing the invalidations phase 1 left, one rollup-day per call
SELECT format('CALL refresh_continuous_aggregate(%L, %L::timestamptz, %L::timestamptz)',
              v.view, d.day, LEAST(d.day + INTERVAL '1 day', date_trunc(v.unit, now())))
  FROM rf016_days d
  CROSS JOIN (VALUES (1, 'aiqg.event_metrics_1m', 'minute'), (2, 'aiqg.event_metrics_1h', 'hour'),
                     (3, 'aiqg.event_metrics_model_1h', 'hour'), (4, 'aiqg.event_metrics_actor_1h', 'hour'),
                     (5, 'aiqg.event_metrics_actor_counts_1h', 'hour'), (6, 'aiqg.event_metrics_cache_1h', 'hour'),
                     (7, 'aiqg.event_metrics_clear_1h', 'hour'), (8, 'aiqg.event_metrics_channel_1h', 'hour')) AS v(ord, view, unit)
 WHERE to_regclass(v.view) IS NOT NULL
   AND d.day < date_trunc(v.unit, now())
 ORDER BY d.day, v.ord
\gexec

\echo phase 3: verifying every column = its definition on every retained row

DO $$
DECLARE
  bad_def bigint; bad_cast bigint; stale bigint;
BEGIN
  SELECT count(*) FILTER (WHERE
           synthetic        IS DISTINCT FROM (COALESCE(x.d->>'synthetic', '') = 'true')
        OR tools_declared   IS DISTINCT FROM (COALESCE(x.d->>'tools_declared', '') = 'true')
        OR schema_requested IS DISTINCT FROM (COALESCE(x.d->>'schema_requested', '') = 'true')
        OR locale           IS DISTINCT FROM NULLIF(BTRIM(COALESCE(NULLIF(x.d->>'target_locale', ''),
                                    NULLIF(x.d->'labels'->>'target_locale', ''), x.d->'labels'->>'locale')), '')
        OR locale_tier      IS DISTINCT FROM x.d->>'locale_tier'
        OR pack             IS DISTINCT FROM x.d->>'pack'
           -- not filled here: the readers switch their source-app denylist
           -- to this existing column with the others, so it must agree too
        OR COALESCE(source_app, '') IS DISTINCT FROM COALESCE(x.d->>'source_app', '')),
         -- the readers' spelling: raises on a value ::boolean rejects, which
         -- is the read-time behaviour too
         count(*) FILTER (WHERE
           synthetic        IS DISTINCT FROM COALESCE((x.d->>'synthetic')::boolean, false)
        OR tools_declared   IS DISTINCT FROM COALESCE((x.d->>'tools_declared')::boolean, false)
        OR schema_requested IS DISTINCT FROM COALESCE((x.d->>'schema_requested')::boolean, false))
    INTO bad_def, bad_cast
    FROM aiqg.event_metrics e
    CROSS JOIN LATERAL (SELECT e.raw->'data' AS d OFFSET 0) x;
  RAISE NOTICE 'event_metrics: % rows differ from the definitions, % from the ::boolean spelling', bad_def, bad_cast;
  IF bad_def + bad_cast > 0 THEN
    SELECT count(*) INTO stale
      FROM aiqg.event_metrics e
      CROSS JOIN LATERAL (SELECT e.raw->'data' AS d OFFSET 0) x
     WHERE e.time > now() - INTERVAL '30 minutes'
       AND (synthetic      IS DISTINCT FROM (COALESCE(x.d->>'synthetic', '') = 'true')
         OR tools_declared IS DISTINCT FROM (COALESCE(x.d->>'tools_declared', '') = 'true')
         OR locale         IS DISTINCT FROM NULLIF(BTRIM(COALESCE(NULLIF(x.d->>'target_locale', ''),
                                  NULLIF(x.d->'labels'->>'target_locale', ''), x.d->'labels'->>'locale')), '')
         OR pack           IS DISTINCT FROM x.d->>'pack');
    RAISE EXCEPTION 'columns and definitions disagree (% recent rows look like an old writer). Deploy the step-2 writers, then re-run this script. Marker NOT recorded.', stale;
  END IF;
END $$;

\echo phase 4: recording the marker

INSERT INTO aiqg.backfill_status (name, covered_from, covered_to, rows_updated, note)
SELECT 'event_metrics_raw_flag_columns', :'raw_start'::timestamptz, now(), events,
       format('016: synthetic, tools_declared, schema_requested, locale, locale_tier, pack filled on %s event rows; verified equal to the read-time definitions', events)
  FROM rf016_counts
ON CONFLICT (name) DO UPDATE SET completed_at = now(), covered_from = EXCLUDED.covered_from,
       covered_to = EXCLUDED.covered_to, rows_updated = aiqg.backfill_status.rows_updated + EXCLUDED.rows_updated,
       note = EXCLUDED.note;

SELECT * FROM aiqg.backfill_status WHERE name = 'event_metrics_raw_flag_columns';
